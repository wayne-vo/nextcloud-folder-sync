import Foundation
import AppKit

/// Updates the app from the GitHub "latest" release.
///
/// Files downloaded by the app itself carry no quarantine flag, so macOS
/// doesn't ask "Open anyway?" after an update. When the running app has a
/// real (non ad-hoc) signature, an update is only installed if it was signed
/// by the same certificate.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    static let releaseAPI = URL(string: "https://api.github.com/repos/wayne-vo/nextcloud-folder-sync/releases/tags/latest")!

    struct Release: Equatable {
        let build: Int
        let dmg: URL
    }

    @Published private(set) var available: Release?
    @Published private(set) var message = ""
    @Published private(set) var installing = false
    @Published var autoInstall: Bool {
        didSet { UserDefaults.standard.set(autoInstall, forKey: "autoUpdate") }
    }

    let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    private var timer: Timer?

    init() {
        autoInstall = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true
    }

    func start() {
        Task { await check() }
        timer = Timer.scheduledTimer(withTimeInterval: 3 * 3600, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check() }
        }
    }

    func check(userInitiated: Bool = false) async {
        if userInitiated { message = L("Checking for updates …") }
        var request = URLRequest(url: Self.releaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = json["name"] as? String,
              let range = name.range(of: #"Build \d+"#, options: .regularExpression),
              let build = Int(name[range].dropFirst("Build ".count)),
              let assets = json["assets"] as? [[String: Any]],
              let asset = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".dmg") == true }),
              let link = asset["browser_download_url"] as? String,
              let url = URL(string: link) else {
            if userInitiated { message = L("Could not check for updates") }
            return
        }
        guard build > currentBuild else {
            available = nil
            if userInitiated { message = L("The app is up to date") }
            return
        }
        available = Release(build: build, dmg: url)
        message = ""
        if autoInstall { install() }
    }

    func install() {
        guard let release = available, !installing else { return }
        let appPath = Bundle.main.bundlePath
        guard appPath.hasPrefix("/Applications/") else {
            message = L("Move the app to Applications to install updates")
            return
        }
        // Never swap the app in the middle of a sync.
        if AppState.shared.isBusy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.install() }
            return
        }
        installing = true
        message = L("Installing update …")
        Task {
            do {
                let newApp = try await Self.prepare(release.dmg)
                Self.swapAndRelaunch(newApp: newApp, appPath: appPath)
            } catch {
                installing = false
                message = String(format: L("Update failed: %@"), error.localizedDescription)
            }
        }
    }

    // MARK: Steps

    struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Downloads the DMG and copies the app out of it into a temporary folder.
    nonisolated private static func prepare(_ dmg: URL) async throws -> String {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("NextcloudFolderSync-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        let (downloaded, response) = try await URLSession.shared.download(from: dmg)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("download failed") }
        let dmgPath = work.appendingPathComponent("update.dmg").path
        try FileManager.default.moveItem(atPath: downloaded.path, toPath: dmgPath)

        let mount = work.appendingPathComponent("mnt").path
        guard run("/usr/bin/hdiutil", ["attach", dmgPath, "-nobrowse", "-readonly", "-noautoopen",
                                       "-mountpoint", mount, "-quiet"]).code == 0 else {
            throw UpdateError("could not open the disk image")
        }
        defer { _ = run("/usr/bin/hdiutil", ["detach", mount, "-quiet", "-force"]) }

        let apps = (try? FileManager.default.contentsOfDirectory(atPath: mount))?.filter { $0.hasSuffix(".app") } ?? []
        guard let appName = apps.first else { throw UpdateError("no app in the disk image") }
        let newApp = work.appendingPathComponent(appName).path
        guard run("/usr/bin/ditto", [mount + "/" + appName, newApp]).code == 0 else {
            throw UpdateError("could not copy the app")
        }

        // Integrity, and – if we are properly signed – same signer.
        guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp]).code == 0 else {
            throw UpdateError("invalid signature")
        }
        let current = Bundle.main.bundlePath
        if !isAdHoc(current) {
            let mine = designatedRequirement(current)
            guard !mine.isEmpty, mine == designatedRequirement(newApp) else {
                throw UpdateError("signed by someone else – not installed")
            }
        }
        return newApp
    }

    /// Replaces the app once this process has quit, then starts the new version.
    private static func swapAndRelaunch(newApp: String, appPath: String) {
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.3; done
        rm -rf "$3.old"
        mv "$3" "$3.old" && mv "$2" "$3" && rm -rf "$3.old"
        [ -d "$3" ] || mv "$3.old" "$3"
        xattr -dr com.apple.quarantine "$3" 2>/dev/null
        open "$3"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "updater", String(ProcessInfo.processInfo.processIdentifier), newApp, appPath]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: Helpers

    nonisolated private static func isAdHoc(_ path: String) -> Bool {
        run("/usr/bin/codesign", ["-dv", path]).output.contains("Signature=adhoc")
    }

    nonisolated private static func designatedRequirement(_ path: String) -> String {
        let out = run("/usr/bin/codesign", ["-d", "-r-", path]).output
        return out.split(separator: "\n").first(where: { $0.hasPrefix("designated =>") }).map(String.init) ?? ""
    }

    @discardableResult
    nonisolated static func run(_ tool: String, _ args: [String]) -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// Full Disk Access can't be requested by an app – only checked, and the
/// right pane in System Settings opened for the user.
enum FullDiskAccess {
    static var granted: Bool {
        // Only readable with Full Disk Access.
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if fd >= 0 { close(fd); return true }
        return false
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
