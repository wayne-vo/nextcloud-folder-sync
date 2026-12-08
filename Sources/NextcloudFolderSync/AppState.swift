import SwiftUI
import AppKit
import ServiceManagement

struct SyncPair: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Absolute local folder path.
    var localPath: String
    /// Folder path inside the Nextcloud account, without leading slash.
    var remotePath: String
    /// False until the first successful two-way merge (rclone --resync).
    var initialized = false
    /// Exclusions inside this pair:
    /// "/sub/folder/" = folder, "/sub/file.ext" = file (both relative to the pair root),
    /// anything else = rclone glob pattern matched anywhere, e.g. "*.tmp".
    var excludes: [String] = []
    /// Paused individually (independent of the global pause).
    var paused = false

    var displayName: String { (localPath as NSString).lastPathComponent }

    init(localPath: String, remotePath: String) {
        self.localPath = localPath
        self.remotePath = remotePath
    }

    // Tolerant decoding so settings from older versions keep working.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        localPath = try c.decode(String.self, forKey: .localPath)
        remotePath = try c.decode(String.self, forKey: .remotePath)
        initialized = try c.decodeIfPresent(Bool.self, forKey: .initialized) ?? false
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? []
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
    }

    /// True if a local path (absolute, symlinks resolved) is excluded, used to
    /// ignore file events there. Mirrors the rclone filters closely enough.
    func isExcluded(_ path: String, root: String) -> Bool {
        guard path.count > root.count else { return false }
        let rel = String(path.dropFirst(root.count))   // starts with "/"
        let components = rel.split(separator: "/").map(String.init)
        for entry in excludes {
            if entry.hasPrefix("/") {
                if entry.hasSuffix("/") {
                    let dir = String(entry.dropLast())
                    if rel == dir || rel.hasPrefix(entry) { return true }
                } else if rel == entry {
                    return true
                }
            } else if !entry.contains("/") {
                if components.contains(where: { fnmatch(entry, $0, 0) == 0 }) { return true }
            }
        }
        return false
    }
}

struct BlockedItem: Equatable {
    /// Relative to the pair root, "" = the folder itself, nil = unknown.
    var path: String?
    /// "tcc", "tcc-root", "locked", "owner", "protected" or "unknown".
    var reason: String

    var message: String {
        let name = (path ?? "").split(separator: "/").joined(separator: "/")
        switch reason {
        case "tcc":
            return L("No access to the folder – check Privacy & Security settings")
        case "tcc-root":
            return L("macOS denies access to this folder although Full Disk Access is granted. Remove the app under Full Disk Access and add it again.")
        case "locked":
            return String(format: L("No access to “%@”: the item is locked (Finder → Get Info → Locked)."), name)
        case "owner":
            return String(format: L("No access to “%@”: it belongs to another user."), name)
        case "protected":
            return String(format: L("No access to “%@”: macOS protects this item. Exclude it from syncing?"), name)
        default:
            return L("No access to an item in this folder – see the log for details.")
        }
    }

    var needsSettings: Bool { reason == "tcc" || reason == "tcc-root" }
    var canExclude: Bool { !(path ?? "").isEmpty }
}

enum PairStatus: Equatable {
    case idle
    case syncing
    case ok(Date)
    case error(String)
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published private(set) var serverURL: String
    @Published private(set) var username: String
    @Published private(set) var pairs: [SyncPair]
    @Published private(set) var status: [UUID: PairStatus] = [:]
    @Published private(set) var needsForce: Set<UUID> = []
    /// Item macOS refused access to in the last run, per pair.
    @Published private(set) var blocked: [UUID: BlockedItem] = [:]
    /// Pairs where one side was emptied; value true = the local folder is empty.
    @Published private(set) var emptySide: [UUID: Bool] = [:]
    /// Pairs where bisync lost its state and a merge needs the user's OK.
    @Published private(set) var needsMerge: Set<UUID> = []
    private var mergeNext: Set<UUID> = []
    /// Live transfer statistics of running syncs.
    @Published private(set) var progress: [UUID: SyncProgress] = [:]
    private var applyEmptyNext: Set<UUID> = []
    /// Runs that should not show up in the UI (periodic background check).
    private var silentIDs: Set<UUID> = []

    /// Apply large deletions and emptied folders without asking.
    /// Everything stays recoverable: Nextcloud keeps a trash bin, and local
    /// files of an emptied folder go to the macOS Trash.
    /// Global pause: nil = running, .distantFuture = until resumed.
    @Published private(set) var pausedUntil: Date? {
        didSet { defaults.set(pausedUntil, forKey: "pausedUntil") }
    }

    @Published var autoApplyDeletions: Bool {
        didSet { defaults.set(autoApplyDeletions, forKey: "autoApplyDeletions") }
    }

    private let defaults = UserDefaults.standard
    private var password: String?
    private var running: Set<UUID> = []
    /// True while any rclone run is active (the updater waits for that).
    var isBusy: Bool { !running.isEmpty || !queued.isEmpty }
    private var pending: Set<UUID> = []
    /// Pairs waiting for a free slot; at most `maxConcurrent` rclone runs at a time.
    private var queued: [UUID] = []
    private let maxConcurrent = 2
    private var forceNext: Set<UUID> = []
    private var lastEtag: [UUID: String] = [:]
    private var debounce: [UUID: DispatchWorkItem] = [:]
    /// Last local file change per pair (FSEvents).
    private var lastLocalChange: [UUID: Date] = [:]
    /// Last full merge (--resync) per pair.
    private var lastResync: [UUID: Date] = [:]
    /// Wait this long after the last local change before a normal run, so a
    /// folder that is being reorganized is listed once, after the moves.
    private let quietBeforeSync: TimeInterval = 10
    /// A merge (--resync) copies both sides onto each other and would bring
    /// back files that are moved or deleted during it: only start one when
    /// nothing has changed locally for this long …
    private let quietBeforeResync: TimeInterval = 60
    /// … and at most once in this period per pair (no endless resync loops).
    private let resyncInterval: TimeInterval = 3600
    private var watchedRoots: [UUID: String] = [:]
    private let watcher = FolderWatcher()
    private var pollTimer: Timer?
    private var fullTimer: Timer?
    private var started = false

    init() {
        serverURL = defaults.string(forKey: "serverURL") ?? ""
        username = defaults.string(forKey: "username") ?? ""
        if let data = defaults.data(forKey: "pairs"),
           let decoded = try? JSONDecoder().decode([SyncPair].self, from: data) {
            pairs = decoded
        } else {
            pairs = []
        }
        password = CredentialStore.load()
        autoApplyDeletions = defaults.object(forKey: "autoApplyDeletions") as? Bool ?? true
        pausedUntil = defaults.object(forKey: "pausedUntil") as? Date
        // Built-in filters changed (app libraries are no longer skipped):
        // merge every folder once more so nothing turns into a conflict copy.
        if defaults.integer(forKey: "filterVersion") < 3 {
            for i in pairs.indices { pairs[i].initialized = false }
            if let data = try? JSONEncoder().encode(pairs) { defaults.set(data, forKey: "pairs") }
            defaults.set(3, forKey: "filterVersion")
        }
        watcher.onChange = { [weak self] paths in
            Task { @MainActor in self?.handleLocalChanges(paths) }
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        RunningProcesses.cleanUpLeftovers()
        if defaults.object(forKey: "launchAtLoginConfigured") == nil {
            setLaunchAtLogin(true)
            defaults.set(true, forKey: "launchAtLoginConfigured")
        }
        restartWatcher()
        // Server side: cheap ETag check of each folder.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollRemote() }
        }
        // Safety net: full run every 15 minutes.
        fullTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncAll(silent: true) }
        }
        syncAll()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Login item: \(error.localizedDescription)")
        }
    }

    var launchAtLoginEnabled: Bool { SMAppService.mainApp.status == .enabled }

    // MARK: Account

    var isConfigured: Bool {
        !serverURL.isEmpty && !username.isEmpty && !(password ?? "").isEmpty
    }

    var hasPassword: Bool { !(password ?? "").isEmpty }

    /// https://host/remote.php/dav/files/<user>
    /// Folder of a pair in the Nextcloud web interface.
    func webURL(for pair: SyncPair) -> URL? {
        guard let dav = davBase?.absoluteString,
              let range = dav.range(of: "/remote.php/") else { return nil }
        let server = String(dav[..<range.lowerBound])
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        let dir = ("/" + pair.remotePath).addingPercentEncoding(withAllowedCharacters: allowed) ?? "/"
        return URL(string: server + "/apps/files/files?dir=" + dir)
    }

    var davBase: URL? {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !username.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        if let r = s.range(of: "/remote.php") { s = String(s[..<r.lowerBound]) }
        if let r = s.range(of: "/index.php") { s = String(s[..<r.lowerBound]) }
        while s.hasSuffix("/") { s.removeLast() }
        let user = username.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? username
        return URL(string: s + "/remote.php/dav/files/" + user)
    }

    func saveAccount(server: String, user: String, newPassword: String) {
        let changed = server != serverURL || user != username
        serverURL = server
        username = user
        defaults.set(server, forKey: "serverURL")
        defaults.set(user, forKey: "username")
        if !newPassword.isEmpty {
            CredentialStore.save(newPassword)
            password = newPassword
        }
        if changed {
            // Different account → merge everything again, never delete.
            for i in pairs.indices { pairs[i].initialized = false }
            savePairs()
            lastEtag = [:]
        }
    }

    func testConnection() async -> (ok: Bool, message: String) {
        guard let url = davBase, let pw = password, !pw.isEmpty else {
            return (false, L("Incomplete details"))
        }
        do {
            let (code, _) = try await WebDAV.propfind(url: url, user: username, password: pw)
            switch code {
            case 207: return (true, L("Connection OK"))
            case 401: return (false, L("Wrong user name or app password"))
            case 404: return (false, L("User not found on server"))
            default: return (false, String(format: L("Server responded with status %lld"), code))
            }
        } catch {
            return (false, L("Server not reachable"))
        }
    }

    // MARK: Pairs

    func addPair(local: String, remote: String) {
        let cleaned = remote.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let pair = SyncPair(localPath: local, remotePath: cleaned)
        pairs.append(pair)
        savePairs()
        restartWatcher()
        requestSync(pair.id)
    }

    func removePair(_ id: UUID) {
        pairs.removeAll { $0.id == id }
        status[id] = nil
        queued.removeAll { $0 == id }
        needsForce.remove(id)
        emptySide[id] = nil
        lastEtag[id] = nil
        savePairs()
        restartWatcher()
    }

    /// Changing filters → merge both sides once more (--resync never deletes),
    /// so bisync doesn't mistake newly excluded files for deletions.
    func setExcludes(_ id: UUID, _ excludes: [String]) {
        guard let index = pairs.firstIndex(where: { $0.id == id }),
              pairs[index].excludes != excludes else { return }
        pairs[index].excludes = excludes
        pairs[index].initialized = false
        savePairs()
        requestSync(id)
    }

    /// Adds the item macOS refused access to as an exclusion of its pair.
    func excludeBlocked(_ id: UUID) {
        guard let pair = pairs.first(where: { $0.id == id }),
              let rel = blocked[id]?.path, !rel.isEmpty else { return }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: pair.localPath + rel, isDirectory: &isDir)
        let entry = isDir.boolValue ? rel + "/" : rel
        guard !pair.excludes.contains(entry) else { return }
        blocked[id] = nil
        setExcludes(id, pair.excludes + [entry])
    }

    func containsPair(local: String) -> Bool {
        let real = Self.realPath(local)
        return pairs.contains { Self.realPath($0.localPath) == real }
    }

    private func savePairs() {
        if let data = try? JSONEncoder().encode(pairs) {
            defaults.set(data, forKey: "pairs")
        }
    }

    private func restartWatcher() {
        watchedRoots = Dictionary(uniqueKeysWithValues: pairs.map { ($0.id, Self.realPath($0.localPath)) })
        watcher.start(paths: Array(watchedRoots.values))
    }

    nonisolated static func realPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: Triggers

    private func handleLocalChanges(_ paths: [String]) {
        var hit: Set<UUID> = []
        for path in paths {
            let name = (path as NSString).lastPathComponent
            if name == ".DS_Store" || name.hasPrefix("._") { continue }
            for (id, root) in watchedRoots where path == root || path.hasPrefix(root + "/") {
                if let pair = pairs.first(where: { $0.id == id }), pair.isExcluded(path, root: root) { continue }
                hit.insert(id)
            }
        }
        let now = Date()
        for id in hit {
            lastLocalChange[id] = now
            scheduleSync(id, delay: quietBeforeSync)
        }
    }

    private func scheduleSync(_ id: UUID, delay: Double) {
        debounce[id]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.requestSync(id) }
        }
        debounce[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func pollRemote() {
        if let until = pausedUntil, until <= Date() { resumeAll() }
        guard isConfigured, let base = davBase, let pw = password else { return }
        let user = username
        for pair in pairs where pair.initialized && !running.contains(pair.id) {
            let id = pair.id
            let url = base.appendingPathComponent(pair.remotePath)
            Task {
                guard let tag = try? await WebDAV.etag(url: url, user: user, password: pw) else { return }
                if self.lastEtag[id] != tag { self.requestSync(id) }
            }
        }
    }

    private func refreshEtag(_ id: UUID) {
        guard let base = davBase, let pw = password,
              let pair = pairs.first(where: { $0.id == id }) else { return }
        let url = base.appendingPathComponent(pair.remotePath)
        let user = username
        Task {
            if let tag = try? await WebDAV.etag(url: url, user: user, password: pw) {
                self.lastEtag[id] = tag
            }
        }
    }

    // MARK: Sync

    /// `silent`: background safety check – no "Syncing …" status, no icon change.
    func syncAll(silent: Bool = false) {
        for pair in pairs { requestSync(pair.id, silent: silent) }
    }

    func requestSync(_ id: UUID, force: Bool = false, applyEmpty: Bool = false, merge: Bool = false, silent: Bool = false) {
        guard isConfigured, let base = davBase, let pw = password,
              let pair = pairs.first(where: { $0.id == id }) else { return }
        if isPaused(id) { return }
        // Let ongoing local changes (e.g. moving many folders) settle first.
        let quiet = lastLocalChange[id].map { Date().timeIntervalSince($0) } ?? .infinity
        let neededQuiet = pair.initialized ? quietBeforeSync : quietBeforeResync
        if quiet < neededQuiet, !running.contains(id) {
            scheduleSync(id, delay: neededQuiet - quiet + 1)
            return
        }
        // A visible request always wins over a silent background check.
        if silent {
            if !running.contains(id), !queued.contains(id) { silentIDs.insert(id) }
        } else {
            silentIDs.remove(id)
        }
        if force { forceNext.insert(id) }
        if applyEmpty { applyEmptyNext.insert(id) }
        if merge { mergeNext.insert(id) }
        // Waiting for the user's OK to merge: background triggers change nothing.
        if needsMerge.contains(id), !mergeNext.contains(id) { return }
        if running.contains(id) {
            pending.insert(id)
            return
        }
        if running.count >= maxConcurrent {
            if !queued.contains(id) { queued.append(id) }
            return
        }
        queued.removeAll { $0 == id }
        running.insert(id)
        if !silentIDs.contains(id) { status[id] = .syncing }
        var job = SyncJob(pair: pair,
                          davURL: base.absoluteString,
                          user: username,
                          password: pw,
                          force: forceNext.remove(id) != nil || autoApplyDeletions)
        job.applyEmpty = applyEmptyNext.remove(id) != nil || autoApplyDeletions
        let sinceResync = lastResync[id].map { Date().timeIntervalSince($0) } ?? .infinity
        job.allowAutoResync = quiet >= quietBeforeResync && sinceResync >= resyncInterval
        job.allowMerge = mergeNext.remove(id) != nil
        job.onResync = {
            Task { @MainActor [weak self] in self?.lastResync[id] = Date() }
        }
        job.onProgress = { snapshot in
            Task { @MainActor [weak self] in self?.updateProgress(id, snapshot) }
        }
        job.onActivity = { items in
            Task { @MainActor in ActivityLog.shared.add(items) }
        }
        Task {
            let result = await Task.detached(priority: .utility) { job.run() }.value
            self.finish(id, result)
        }
    }

    private func updateProgress(_ id: UUID, _ snapshot: SyncProgress) {
        guard running.contains(id) else { return }
        progress[id] = snapshot
        // A silent background check that actually moves files becomes visible.
        if snapshot.isTransferring, silentIDs.remove(id) != nil {
            status[id] = .syncing
        }
    }

    private func finish(_ id: UUID, _ result: SyncResult) {
        running.remove(id)
        progress[id] = nil
        let wasSilent = silentIDs.remove(id) != nil
        guard let index = pairs.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .success:
            if !pairs[index].initialized {
                pairs[index].initialized = true
                savePairs()
            }
            // A silent check that found everything fine leaves the display untouched.
            if case .ok = status[id] ?? .idle, wasSilent {} else { status[id] = .ok(Date()) }
            needsForce.remove(id)
            needsMerge.remove(id)
            emptySide[id] = nil
            blocked[id] = nil
            refreshEtag(id)
            ConflictCenter.shared.scheduleScan()
        case .failure(let message, let force):
            status[id] = .error(message)
            if force { needsForce.insert(id) }
        case .emptySide(let local):
            emptySide[id] = local
            status[id] = .error(local
                ? L("The folder on this Mac is empty. Empty it in Nextcloud too?")
                : L("The folder in Nextcloud is empty. Empty it on this Mac too?"))
        case .noAccess(let path, let reason):
            let item = BlockedItem(path: path, reason: reason)
            blocked[id] = item
            status[id] = .error(item.message)
        case .retryLater(let message):
            status[id] = .error(message)
            scheduleSync(id, delay: 60)
        case .needsMerge:
            needsMerge.insert(id)
            status[id] = .error(L("Sync state lost. Merge both sides? Files deleted or moved since the last sync may come back."))
        case .waitForQuiet(let message):
            status[id] = .error(message)
            let sinceResync = lastResync[id].map { Date().timeIntervalSince($0) } ?? .infinity
            scheduleSync(id, delay: max(quietBeforeResync, resyncInterval - sinceResync) + 1)
        }
        if pending.remove(id) != nil {
            scheduleSync(id, delay: 1)
        }
        while running.count < maxConcurrent, !queued.isEmpty {
            let next = queued.removeFirst()
            requestSync(next, silent: silentIDs.contains(next))
        }
    }

    // MARK: Pause

    var isGloballyPaused: Bool {
        guard let until = pausedUntil else { return false }
        return until > Date()
    }

    func isPaused(_ id: UUID) -> Bool {
        isGloballyPaused || (pairs.first(where: { $0.id == id })?.paused ?? false)
    }

    /// `until` nil = until resumed. A sync that is already running finishes first.
    func pauseAll(until: Date?) {
        pausedUntil = until ?? .distantFuture
        queued.removeAll()
    }

    func resumeAll() {
        pausedUntil = nil
        syncAll()
    }

    func setPaused(_ id: UUID, _ paused: Bool) {
        guard let index = pairs.firstIndex(where: { $0.id == id }) else { return }
        pairs[index].paused = paused
        savePairs()
        if paused {
            queued.removeAll { $0 == id }
        } else {
            requestSync(id)
        }
    }

    private func showsPaused(_ id: UUID) -> Bool {
        isPaused(id) && !running.contains(id)
    }

    // MARK: Presentation

    var menuIcon: String {
        if !isConfigured || pairs.isEmpty { return "icloud.slash" }
        if isGloballyPaused { return "pause.circle" }
        let values = pairs.map { status[$0.id] ?? .idle }
        if values.contains(where: { if case .error = $0 { return true } else { return false } }) {
            return "exclamationmark.icloud"
        }
        if values.contains(.syncing) { return "arrow.triangle.2.circlepath.icloud" }
        return "checkmark.icloud"
    }

    var summary: String {
        if !isConfigured { return L("Not set up") }
        if pairs.isEmpty { return L("No folders selected") }
        if let until = pausedUntil, isGloballyPaused {
            return until == .distantFuture ? L("Paused") : String(format: L("Paused until %@"), Self.format(until))
        }
        let values = pairs.map { status[$0.id] ?? .idle }
        let errors = values.filter { if case .error = $0 { return true } else { return false } }.count
        if errors > 0 { return errors == 1 ? L("1 folder with a problem") : String(format: L("%lld folders with problems"), errors) }
        if values.contains(.syncing) { return L("Syncing …") }
        return L("Everything in sync")
    }

    func statusText(_ id: UUID) -> String {
        if showsPaused(id) { return L("Paused") }
        switch status[id] ?? .idle {
        case .idle: return L("Waiting")
        case .syncing:
            if let p = progress[id], p.isTransferring {
                return String(format: L("Syncing … %@"), Self.progressLine(p))
            }
            return L("Syncing …")
        case .ok(let date): return String(format: L("In sync (%@)"), Self.format(date))
        case .error(let message): return message
        }
    }

    func symbol(for id: UUID) -> String {
        if showsPaused(id) { return "pause.circle.fill" }
        switch status[id] ?? .idle {
        case .idle: return "clock"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .ok: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    func color(for id: UUID) -> Color {
        if showsPaused(id) { return .secondary }
        switch status[id] ?? .idle {
        case .idle: return .secondary
        case .syncing: return .blue
        case .ok: return .green
        case .error: return .orange
        }
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func speed(_ value: Double) -> String {
        bytes(Int64(value)) + "/s"
    }

    /// "12 MB of 45 MB · 2.1 MB/s · 15 s left"
    static func progressLine(_ p: SyncProgress) -> String {
        var parts: [String] = []
        if p.totalBytes > 0 {
            parts.append(String(format: L("%@ of %@"), bytes(p.bytes), bytes(p.totalBytes)))
        }
        if p.speed > 0 { parts.append(speed(p.speed)) }
        if let eta = p.eta, eta > 0 {
            let f = DateComponentsFormatter()
            f.unitsStyle = .abbreviated
            f.maximumUnitCount = 2
            if let text = f.string(from: eta) {
                parts.append(String(format: L("%@ left"), text))
            }
        }
        return parts.joined(separator: " · ")
    }

    static func format(_ date: Date) -> String {
        let f = DateFormatter()
        if Calendar.current.isDateInToday(date) {
            f.dateStyle = .none
            f.timeStyle = .short
        } else {
            f.setLocalizedDateFormatFromTemplate("ddMMjjmm")
        }
        return f.string(from: date)
    }
}
