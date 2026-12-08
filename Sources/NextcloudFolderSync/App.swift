import SwiftUI
import AppKit
import Combine

@main
struct NextcloudFolderSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    // The menu bar item is a classic NSStatusItem + NSPopover (see
    // StatusBarController): unlike MenuBarExtra windows, a popover also
    // shrinks when its content gets smaller.
    var body: some Scene {
        Settings { EmptyView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBar: StatusBarController?

    func applicationWillTerminate(_ notification: Notification) {
        RunningProcesses.terminateAll()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let state = AppState.shared
            self.statusBar = StatusBarController(state: state)
            state.start()
            ConflictCenter.shared.scheduleScan(now: true)
            Updater.shared.start()
            if !state.isConfigured || state.pairs.isEmpty {
                SettingsWindow.show()
            }
        }
    }
}

/// Settings live in a plain NSWindow so they can be opened from anywhere
/// (menu, first launch) without relying on SwiftUI window scenes.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(state: AppState.shared))
            let w = NSWindow(contentViewController: host)
            w.title = "Nextcloud Folder Sync"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The panel that opens from the menu bar icon: status per folder and,
/// while syncing, the files being transferred with progress and speed.
struct MenuPanel: View {
    @ObservedObject var state: AppState
    @ObservedObject private var updater = Updater.shared
    @ObservedObject private var activity = ActivityLog.shared
    @ObservedObject private var conflicts = ConflictCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: state.menuIcon)
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Nextcloud Folder Sync").font(.headline)
                    Text(verbatim: state.summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !state.pairs.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(state.pairs) { pair in
                            PanelPairRow(pair: pair, state: state)
                                .contextMenu {
                                    Button(pair.paused ? L("Resume this folder") : L("Pause this folder")) {
                                        state.setPaused(pair.id, !pair.paused)
                                    }
                                    Button("Sync now") { state.requestSync(pair.id) }
                                    Divider()
                                    Button("Show in Finder") {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: pair.localPath, isDirectory: true))
                                    }
                                    if let url = state.webURL(for: pair) {
                                        Button("Open in Nextcloud") { NSWorkspace.shared.open(url) }
                                    }
                                }
                        }
                    }
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }

            if !conflicts.items.isEmpty {
                Divider()
                Button { ConflictsWindow.show() } label: {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(conflicts.items.count == 1
                             ? L("1 conflict")
                             : String(format: L("%lld conflicts"), conflicts.items.count))
                            .font(.callout)
                        Spacer()
                        Text("Resolve …").font(.caption).foregroundStyle(.blue)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if !activity.items.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Recently synced").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear") { activity.clear() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                    ForEach(activity.items.prefix(6)) { item in
                        RecentRow(item: item)
                    }
                }
            }

            if let release = updater.available, !updater.autoInstall {
                Divider()
                HStack {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.blue)
                    Text(String(format: L("Build %lld is available"), release.build)).font(.caption)
                    Spacer()
                    Button("Install") { updater.install() }
                        .controlSize(.small)
                }
            }

            Divider()
            HStack {
                Button { state.syncAll() } label: { Label("Sync now", systemImage: "arrow.clockwise") }
                    .disabled(!state.isConfigured || state.pairs.isEmpty || state.isGloballyPaused)
                if state.isGloballyPaused {
                    Button { state.resumeAll() } label: { Label("Resume", systemImage: "play.fill") }
                } else {
                    Menu {
                        Button("For 1 hour") { state.pauseAll(until: Date().addingTimeInterval(3600)) }
                        Button("For 3 hours") { state.pauseAll(until: Date().addingTimeInterval(3 * 3600)) }
                        Button("Until tomorrow morning") {
                            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
                            let morning = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: tomorrow)
                            state.pauseAll(until: morning)
                        }
                        Divider()
                        Button("Until I resume") { state.pauseAll(until: nil) }
                    } label: {
                        Label("Pause", systemImage: "pause.fill")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!state.isConfigured || state.pairs.isEmpty)
                }
                Spacer()
                Button { SettingsWindow.show() } label: { Image(systemName: "gearshape") }
                    .help("Settings …")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .help("Quit")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Menu bar icon with a popover that always fits its content.
@MainActor
final class StatusBarController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var subscription: AnyCancellable?
    private var currentIcon = ""

    init(state: AppState) {
        super.init()
        let host = NSHostingController(rootView: MenuPanel(state: state))
        host.sizingOptions = .preferredContentSize   // popover follows the panel's size
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true

        if let button = item.button {
            button.target = self
            button.action = #selector(toggle)
        }
        setIcon(state.menuIcon)
        subscription = state.objectWillChange.sink { [weak self] _ in
            // objectWillChange fires before the change – read the value afterwards.
            DispatchQueue.main.async { self?.setIcon(AppState.shared.menuIcon) }
        }
    }

    private func setIcon(_ name: String) {
        guard name != currentIcon else { return }
        currentIcon = name
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Nextcloud Folder Sync")
        image?.isTemplate = true
        item.button?.image = image
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func close() {
        popover.performClose(nil)
    }
}

private struct PanelPairRow: View {
    let pair: SyncPair
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: state.symbol(for: pair.id))
                    .foregroundStyle(state.color(for: pair.id))
                    .frame(width: 16)
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: pair.localPath, isDirectory: true))
                } label: {
                    Text(verbatim: pair.displayName).fontWeight(.medium)
                }
                .buttonStyle(.plain)
                .help("Show in Finder")
                Spacer()
                if progress == nil && !isError {
                    Text(verbatim: state.statusText(pair.id))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let url = state.webURL(for: pair) {
                    Button { NSWorkspace.shared.open(url) } label: {
                        Image(systemName: "globe")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Open in Nextcloud")
                }
            }
            if let p = progress {
                ProgressView(value: p.fraction)
                    .progressViewStyle(.linear)
                Text(verbatim: AppState.progressLine(p))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(p.files.prefix(6)) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(verbatim: (file.name as NSString).lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file.name)
                        Spacer(minLength: 4)
                        Text(verbatim: "\(file.percentage) %")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(verbatim: file.speed > 0 ? AppState.speed(file.speed) : AppState.bytes(file.size))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 78, alignment: .trailing)
                    }
                    ProgressView(value: Double(file.percentage), total: 100)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                }
                if p.files.count > 6 {
                    Text(String(format: L("+ %lld more"), p.files.count - 6))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if isError {
                Text(verbatim: state.statusText(pair.id))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if state.needsMerge.contains(pair.id) {
                    RecoveryButtons(pair: pair)
                }
                if let item = state.blocked[pair.id] {
                    HStack(spacing: 6) {
                        if item.canExclude {
                            Button("Exclude from sync") { state.excludeBlocked(pair.id) }
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting(
                                    [URL(fileURLWithPath: pair.localPath + (item.path ?? ""))])
                            }
                        }
                        if item.needsSettings {
                            Button("Open System Settings") { FullDiskAccess.openSettings() }
                        }
                        Button("Show log") { NSWorkspace.shared.open(SyncLog.dir) }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var isError: Bool {
        if case .error = state.status[pair.id] ?? .idle { return true }
        return false
    }

    /// Only shown while files are actually moving.
    private var progress: SyncProgress? {
        guard let p = state.progress[pair.id], p.isTransferring,
              case .syncing = state.status[pair.id] ?? .idle else { return nil }
        return p
    }
}

/// Choices after bisync lost its state, each confirmed in a dialog.
struct RecoveryButtons: View {
    let pair: SyncPair
    var showLog = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("Take over Nextcloud") { confirmRecovery(pair, .keepNextcloud) }
            Button("Take over this Mac") { confirmRecovery(pair, .keepMac) }
            HStack(spacing: 6) {
                Button("Merge both sides") { confirmRecovery(pair, .merge) }
                if showLog {
                    Button("Show log") { NSWorkspace.shared.open(SyncLog.dir) }
                }
            }
        }
        .controlSize(.small)
    }
}

@MainActor
func confirmRecovery(_ pair: SyncPair, _ recovery: Recovery) {
    let alert = NSAlert()
    let name = pair.displayName
    switch recovery {
    case .keepNextcloud:
        alert.messageText = String(format: L("Make “%@” on this Mac match Nextcloud?"), name)
        alert.informativeText = L("Use this if you last worked in Nextcloud (web, Finder “Locations”). Files on this Mac that are not in Nextcloud, or differ from it, are moved to the macOS Trash.")
    case .keepMac:
        alert.messageText = String(format: L("Make “%@” in Nextcloud match this Mac?"), name)
        alert.informativeText = L("Use this if you last worked in the folder on this Mac. Files in Nextcloud that are not on this Mac are moved to the Nextcloud trash bin, changed files stay in the version history.")
    case .merge:
        alert.messageText = String(format: L("Merge both sides of “%@”?"), name)
        alert.informativeText = L("Nothing is deleted: each side gets everything the other one has. Files deleted or moved since the last sync come back.")
    }
    alert.addButton(withTitle: L("Continue"))
    alert.addButton(withTitle: L("Cancel"))
    NSApp.activate(ignoringOtherApps: true)
    if alert.runModal() == .alertFirstButtonReturn {
        AppState.shared.requestSync(pair.id, recovery: recovery)
    }
}
