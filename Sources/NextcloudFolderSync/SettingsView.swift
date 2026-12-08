import SwiftUI
import AppKit

private struct NewPair: Identifiable {
    let id = UUID()
    let local: String
    let suggestedRemote: String
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var updater = Updater.shared

    @State private var server = ""
    @State private var fullDiskAccess = FullDiskAccess.granted
    @State private var user = ""
    @State private var password = ""
    @State private var testMessage = ""
    @State private var testOK = false
    @State private var testing = false
    @State private var newPair: NewPair?
    @State private var editingExcludes: SyncPair?
    @State private var warning: String?
    @State private var launchAtLogin = false

    var body: some View {
        Form {
            Section("Nextcloud account") {
                TextField("Server", text: $server, prompt: Text("https://cloud.example.com"))
                TextField("User name", text: $user)
                SecureField("App password", text: $password,
                            prompt: state.hasPassword ? Text("saved – fill in only to change") : nil)
                HStack(spacing: 10) {
                    Button("Save & test") { saveAccount() }
                        .disabled(server.isEmpty || user.isEmpty || testing
                                  || (password.isEmpty && !state.hasPassword))
                    if testing { ProgressView().controlSize(.small) }
                    if !testMessage.isEmpty {
                        Label(testMessage, systemImage: testOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(testOK ? .green : .red)
                    }
                }
                Text("Create an app password: Nextcloud in the browser → Personal settings → Security → “Create new app password”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Synced folders") {
                if state.pairs.isEmpty {
                    Text("No folders connected yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.pairs) { pair in
                    PairRow(pair: pair, state: state) { editingExcludes = pair }
                }
                Button("Add folder …") { chooseFolder() }
                    .disabled(!state.isConfigured)
            }

            Section("Access") {
                HStack {
                    Label(fullDiskAccess ? L("Full Disk Access granted") : L("No Full Disk Access"),
                          systemImage: fullDiskAccess ? "checkmark.shield.fill" : "shield")
                        .foregroundStyle(fullDiskAccess ? .green : .secondary)
                    Spacer()
                    if !fullDiskAccess {
                        Button("Open System Settings") { FullDiskAccess.openSettings() }
                    }
                }
                Text("Only needed for locations macOS protects specially, such as the Photos library. macOS doesn’t let apps switch this on themselves: turn on “Nextcloud Folder Sync” in the list that opens.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Updates") {
                HStack {
                    Text(verbatim: String(format: L("Version %@ (Build %lld)"), updater.currentVersion, updater.currentBuild))
                    Spacer()
                    if let release = updater.available, !updater.installing {
                        Button(String(format: L("Install Build %lld"), release.build)) { updater.install() }
                    } else {
                        Button("Check now") { Task { await updater.check(userInitiated: true) } }
                            .disabled(updater.installing)
                    }
                }
                Toggle("Install updates automatically", isOn: $updater.autoInstall)
                if !updater.message.isEmpty {
                    Text(verbatim: updater.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Apply deletions without asking", isOn: $state.autoApplyDeletions)
                    .help("Also when a folder is emptied completely or most files are deleted at once. Nextcloud keeps deleted files in its trash bin; files removed on this Mac because a Nextcloud folder was emptied go to the macOS Trash.")
                Toggle("Start automatically at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { value in state.setLaunchAtLogin(value) }
                Button("Show logs") { NSWorkspace.shared.open(SyncLog.dir) }
            } footer: {
                Text("Changes on this Mac are uploaded within seconds, changes on the server are fetched within about a minute. In a conflict the newer file wins; the older one is kept as “name.conflict1”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 620)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fullDiskAccess = FullDiskAccess.granted
        }
        .onAppear {
            fullDiskAccess = FullDiskAccess.granted
            server = state.serverURL
            user = state.username
            launchAtLogin = state.launchAtLoginEnabled
        }
        .sheet(item: $editingExcludes) { pair in
            ExcludesSheet(pair: pair) { excludes in
                state.setExcludes(pair.id, excludes)
            }
        }
        .sheet(item: $newPair) { item in
            AddPairSheet(local: item.local, remote: item.suggestedRemote) { remote in
                state.addPair(local: item.local, remote: remote)
            }
        }
        .alert("Folder not possible", isPresented: Binding(
            get: { warning != nil }, set: { if !$0 { warning = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(warning ?? "")
        }
    }

    private func saveAccount() {
        state.saveAccount(server: server.trimmingCharacters(in: .whitespacesAndNewlines),
                          user: user.trimmingCharacters(in: .whitespacesAndNewlines),
                          newPassword: password)
        password = ""
        testing = true
        testMessage = ""
        Task {
            let result = await state.testConnection()
            testOK = result.ok
            testMessage = result.message
            testing = false
            if result.ok { state.syncAll() }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L("Choose")
        panel.message = L("Which folder on this Mac should be synced?")
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path

        if let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            warning = String(format: L("“%@” is only a link (symlink) to another location. Replace it with a real folder first."), url.lastPathComponent)
            return
        }
        if AppState.realPath(path).contains("/Library/CloudStorage/") {
            warning = L("This folder is inside a cloud provider’s “Locations” area. Choose a regular folder on this Mac.")
            return
        }
        if state.containsPair(local: path) {
            warning = L("This folder is already being synced.")
            return
        }
        newPair = NewPair(local: path, suggestedRemote: url.lastPathComponent)
    }
}

private struct PairRow: View {
    let pair: SyncPair
    @ObservedObject var state: AppState
    let onEditExcludes: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: state.symbol(for: pair.id))
                .foregroundStyle(state.color(for: pair.id))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text((pair.localPath as NSString).abbreviatingWithTildeInPath)
                Text(verbatim: "↔ Nextcloud: /\(pair.remotePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: state.statusText(pair.id))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if !pair.excludes.isEmpty {
                    Text(verbatim: String(format: L("%lld exclusions"), pair.excludes.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let local = state.emptySide[pair.id] {
                    Button(local ? L("Empty in Nextcloud too") : L("Move files on this Mac to the Trash")) {
                        state.requestSync(pair.id, applyEmpty: true)
                    }
                    .controlSize(.small)
                }
                if state.needsMerge.contains(pair.id) {
                    Button("Merge both sides") { state.requestSync(pair.id, merge: true) }
                        .controlSize(.small)
                }
                if state.needsForce.contains(pair.id) {
                    Button("Apply deletions anyway") { state.requestSync(pair.id, force: true) }
                        .controlSize(.small)
                }
            }
            Spacer()
            Button(action: onEditExcludes) { Image(systemName: "line.3.horizontal.decrease.circle") }
                .buttonStyle(.borderless)
                .help("Exclude subfolders or files")
            Button { state.setPaused(pair.id, !pair.paused) } label: {
                Image(systemName: pair.paused ? "play.circle" : "pause.circle")
            }
            .buttonStyle(.borderless)
            .help(pair.paused ? L("Resume this folder") : L("Pause this folder"))
            Button { state.requestSync(pair.id) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Sync now")
            Button { state.removePair(pair.id) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help("Remove connection – files stay on both sides")
        }
        .padding(.vertical, 2)
    }
}

private struct AddPairSheet: View {
    let local: String
    @State var remote: String
    let onAdd: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    init(local: String, remote: String, onAdd: @escaping (String) -> Void) {
        self.local = local
        self._remote = State(initialValue: remote)
        self.onAdd = onAdd
    }

    private var cleaned: String {
        remote.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect folder").font(.headline)
            LabeledContent("On this Mac", value: (local as NSString).abbreviatingWithTildeInPath)
            TextField("In Nextcloud", text: $remote, prompt: Text("e.g. Desktop or Photos/2026"))
            Text("Path inside your Nextcloud. If it doesn’t exist yet, it will be created. The first sync merges both sides – nothing is deleted.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") {
                    onAdd(cleaned)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(cleaned.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// Edit the exclusions of one folder pair.
private struct ExcludesSheet: View {
    let pair: SyncPair
    let onSave: ([String]) -> Void
    @State private var entries: [String]
    @State private var pattern = ""
    @State private var warning: String?
    @Environment(\.dismiss) private var dismiss

    init(pair: SyncPair, onSave: @escaping ([String]) -> Void) {
        self.pair = pair
        self.onSave = onSave
        self._entries = State(initialValue: pair.excludes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(format: L("Exclusions for “%@”"), pair.displayName)).font(.headline)

            List {
                if entries.isEmpty {
                    Text("Nothing excluded – everything in this folder is synced.")
                        .foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.self) { entry in
                    HStack {
                        Image(systemName: icon(for: entry))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(verbatim: label(for: entry))
                        Spacer()
                        Button { entries.removeAll { $0 == entry } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
            }
            .frame(minHeight: 160)

            HStack {
                Button("Choose folders or files …") { choose() }
                Spacer()
            }
            HStack {
                TextField("Pattern", text: $pattern, prompt: Text("e.g. *.lrcat or Previews.lrdata"))
                    .onSubmit(addPattern)
                Button("Add", action: addPattern)
                    .disabled(pattern.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("Patterns apply at any depth: “*.tmp” excludes all .tmp files, “Cache” every file or folder named Cache. Excluded items that are already in Nextcloud stay there until you delete them yourself.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let warning {
                Text(verbatim: warning).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(entries)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500, height: 480)
    }

    private func icon(for entry: String) -> String {
        if !entry.hasPrefix("/") { return "asterisk" }
        return entry.hasSuffix("/") ? "folder" : "doc"
    }

    private func label(for entry: String) -> String {
        guard entry.hasPrefix("/") else { return entry }
        var s = String(entry.dropFirst())
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func addPattern() {
        let p = pattern.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty else { return }
        if !entries.contains(p) { entries.append(p) }
        pattern = ""
    }

    private func choose() {
        warning = nil
        let root = AppState.realPath(pair.localPath)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = L("Exclude")
        panel.message = L("Choose subfolders or files that should not be synced.")
        panel.directoryURL = URL(fileURLWithPath: pair.localPath, isDirectory: true)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = AppState.realPath(url.path)
            guard path.hasPrefix(root + "/") else {
                warning = L("Only items inside the synced folder can be excluded.")
                continue
            }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let entry = String(path.dropFirst(root.count)) + (isDir ? "/" : "")
            if !entries.contains(entry) { entries.append(entry) }
        }
    }
}
