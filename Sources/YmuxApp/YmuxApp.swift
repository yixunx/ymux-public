import SwiftUI
import AppKit
import Combine
import YmuxCore
import YmuxMac

/// The app's entry point, called by the executable (`Sources/YmuxMain`).
package enum AppMain {
    @MainActor package static func run(_ extensions: AppExtensions) {
        AppExtensions.current = extensions
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--message-manager" { exit(ControlCommand.messageManager(Array(arguments.dropFirst()))) }
        if let option = arguments.first(where: { $0.hasPrefix("--") && $0 != "--version" }) {
            fputs("Unknown option: \(option). Supported options: --version, --message-manager <text>.\n", stderr)
            exit(64)
        }
        if arguments.contains("--version") {
            print(AppVersion.description); return
        }
        // Before any page renders: math in Markdown (#317).
        KaTeX.install()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate; app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
enum AppVersion {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "ymux"
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    static let commit = Bundle.main.object(forInfoDictionaryKey: "YmuxCommit") as? String ?? "unknown"
    static let channel = Bundle.main.object(forInfoDictionaryKey: "YmuxChannel") as? String ?? "unpackaged"
    /// What the build leaves out, from its Info.plist: "no phone" for one without phone access
    /// (#310, `scripts/distribute.py --no-phone`); nil for the full app. `--version` prints it; the
    /// About panel doesn't (#457).
    static let variant = Bundle.main.object(forInfoDictionaryKey: "YmuxVariant") as? String
    static var description: String { "\(name) \(version) (build \(build), \(channel), \(commit)\(variant.map { ", " + $0 } ?? ""))" }
}
@MainActor final class WorkspaceCommands: ObservableObject {
    @Published var createRole: String?
    /// Menu and keyboard requests for the workspace view.
    let actions = PassthroughSubject<WorkspaceAction, Never>()
    let keyboard = WorkspaceKeyboard()
    /// Inbox mode (#376): one thing at a time, in this window.
    let inbox = InboxController()
    /// What the window's sidebar keeps while Inbox mode replaces it (open subgoals).
    let sidebarMemory = SidebarMemory()
    /// The window's goal discussion, for switching goals in place (#270).
    let discussion = DiscussionHandle()
    // The workspace view's navigation state, mirrored for menu validation. Not
    // published: menus read it when they open.
    var destination: Destination? { didSet { navigated?() } }
    var tab: GoalTab = .discussion { didSet { navigated?() } }
    /// Called when the mirrored destination or tab changes.
    var navigated: (() -> Void)?
    var inspectorShown = true
    var sidebarShown = true
    /// Whether a canvas is on screen (a goal's Canvas tab or Overview).
    var canvasShown: Bool { destination == .overview || (tab == .canvas && { if case .goal = destination { return true }; return false }()) }
    var goalID: String? { if case .goal(let id) = destination { return id }; return nil }
    /// The review the window shows (#309): its goal and guide.
    var review: (goal: String, guide: String)? { if case .review(let goal, let guide) = destination { return (goal, guide) }; return nil }
    init() {
        keyboard.send = { [weak self] in self?.actions.send($0) }
        keyboard.currentInboxItem = { [weak inbox] in inbox?.current }
    }
    func send(_ action: WorkspaceAction) { actions.send(action) }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    let quickSwitcher = QuickSwitcherController()
    private let update = AppUpdateMonitor()
    /// Quitting and starting again: from the phone, or the update banner (#289).
    private let restart = AppRestart()
    private var notifier: GoalNotifier?
    /// Lets tools such as an Alfred workflow message the goal manager (#218).
    private var control: ControlSocket?
    var model: Coordinator?
    var terminals: TerminalPool?
    /// Workspace windows in the order they opened (#166); the first is primary.
    private(set) var workspaces: [WorkspaceWindow] = []
    /// The window the app's client selection (model.ui) belongs to: the last one made key.
    private(set) var activeWorkspace: WorkspaceWindow? {
        didSet {
            inboxMenuMode = commands.inbox.$session.map { $0 != nil }.removeDuplicates().sink { [weak self] active in
                self?.updateInboxMenu?(active)
            }
        }
    }
    private var inboxMenuMode: AnyCancellable?
    var updateInboxMenu: ((Bool) -> Void)? {
        didSet { updateInboxMenu?(commands.inbox.active) }
    }
    /// Moves ⌘W to its current owner and returns the conversation it would close.
    var updateCloseMenu: (() -> String?)?
    /// Gives the menu bar its keys again when the user changes a shortcut (#519).
    var shortcutObserver: NSObjectProtocol? {
        didSet { if let oldValue { NotificationCenter.default.removeObserver(oldValue) } }
    }
    private var hostWindows: [UUID: NSWindow] = [:]
    private var windowObservers: [UUID: [NSObjectProtocol]] = [:]
    private let idleCommands = WorkspaceCommands()
    /// Menus, shortcuts and the quick switcher act on the active window.
    var commands: WorkspaceCommands { activeWorkspace?.commands ?? idleCommands }
    var window: NSWindow? { activeWorkspace?.window }
    /// Menus whose items depend on the current goal or agent (see WorkspaceMenus.swift).
    var artifactsMenu: NSMenu?
    var reportsToMenu: NSMenu?
    var snoozeMenu: NSMenu?
    private var networkPath: AnyObject?
    private var quitting = false
    private var watchdog: MainThreadWatchdog?
    private var stalls: MainThreadStallRecorder?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let base = AppData.directory
        // Records a main thread blocked for 30 s or more, with every thread's stack (#481).
        let watchdog = MainThreadWatchdog(log: base.appendingPathComponent("main-thread.log")); self.watchdog = watchdog
        SurfaceReaper.shared.onSlow = { [weak watchdog] in watchdog?.note($0) }
        // And stalls of 100 ms or more, which pause typing, with the main thread's stack (#485).
        let stalls = MainThreadStallRecorder(log: base.appendingPathComponent("main-thread-stalls.log")); self.stalls = stalls
        let restartedBy = AppRestart.takeRestartedBy()
        if let restartedBy { RestartLog.append("ymux \(AppRestart.version(AppVersion.version, AppVersion.build)) started from \(Bundle.main.bundlePath) after a restart requested by \(restartedBy)", to: restart.log) }
        do { model = try Coordinator(directory: base, ymuxVersion: AppVersion.version) }
        catch {
            let alert = NSAlert(); alert.messageText = "Cannot open ymux"; alert.informativeText = error.localizedDescription
            if WindowPresentation.staysBehind { NSLog("%@: %@", alert.messageText, alert.informativeText) }
            else { alert.runModal() }
            NSApp.terminate(nil); return
        }
        // Only the installed production app cleans legacy $YMUX_AGY_HELPER entries so Dev builds
        // and private test runs can coexist safely with older production versions.
        model?.cleansLegacyAgyConfig = Bundle.main.bundleIdentifier == "dev.yixunx.ymux"
            && ProcessInfo.processInfo.environment["YMUX_DATA_DIR"] == nil
        let refresh = model?.viewRefresh
        stalls.context = { [weak refresh] duration in
            let typed = refresh.map { Date().timeIntervalSince($0.lastKeyAt) < duration + 0.25 } ?? false
            return "ymux in front: \(NSApp.isActive ? "yes" : "no"), typing: \(typed ? "yes" : "no")"
        }
        #if DEBUG || YMUX_PROBE
        // Restore-timing checks compare concurrency levels (docs/development.md).
        if let n = ProcessInfo.processInfo.environment["YMUX_RESTORE_CONCURRENCY"].flatMap(Int.init) { model?.restoreConcurrency = n }
        #endif
        // Where the reviewer was in each review survives a restart (#376).
        let positions = ReviewPositionStore(file: AppData.directory.appendingPathComponent("review-positions.json"))
        ReviewMemory.shared.positions = positions
        ReviewMemory.shared.startView = { [weak self] id in
            let hosts: [any WorkspaceHost] = [self?.model].compactMap { $0 } + RemoteHosts.shared.hosts
            guard let guide = hosts.lazy.compactMap({ $0.view.reviewGuide(id) }).first else { return .summary }
            return positions.view(for: guide)
        }
        // Theme files first (#207), so a chosen file theme colors the first frame and the terminals.
        model?.startThemeFiles()
        AppIconController.restore(model!.state.settings)
        TerminalRuntime.shared.applyAppearance(model!.state.settings)
        InsertionPoint.install()
        TypingPointer.install()
        let pool = TerminalPool(model: model!); terminals = pool
        // The Mac's terminal backend: Claude and Pi agents run inside Ghostty surfaces.
        model?.terminals = pool
        // Idle background agents hibernate on the Mac (#390); one whose terminal or native panel is in a window isn't idle.
        model?.hibernatesOnThisHost = true
        model?.viewedTerminals = { [weak pool] in
            Set((pool?.views ?? [:]).filter { $0.value.window != nil }.keys)
                .union(VisibleFeedSessions.shared.sessionIDs)
        }
        // Not woken in a maintenance wake, which ends before Claude Code can connect (#405).
        model?.systemFullyAwake = { SystemPower.fullyAwake() }
        // A check ask that failed while the network was gone goes out again once it's back (#412).
        networkPath = SystemPower.watchNetwork { [weak model] online in model?.noteNetwork(online: online) }
        // The goal manager page's reply box (`DiscussionComposer`'s draft): ymux doesn't prompt it while the user writes there (#393).
        if let id = model?.view.topManager?.id, let legacy = UserDefaults.standard.string(forKey: "managerComposerDraft") {
            let key = managerDraftKey(id)
            if UserDefaults.standard.string(forKey: key) == nil { UserDefaults.standard.set(legacy, forKey: key) }
            UserDefaults.standard.removeObject(forKey: "managerComposerDraft")
        }
        model?.managerComposerHasDraft = { id in !(UserDefaults.standard.string(forKey: managerDraftKey(id)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        model?.openLauncher = { NSWorkspace.shared.open($0) }
        // Before any window: views redraw on `viewRefresh`, which waits for pauses in typing (#121).
        KeystrokeMonitor.install(on: model!.viewRefresh)
        // The app's own selection and navigation, before any window or connection (AppClient).
        _ = model!.ui
        restart.quitting = { [weak self] in self?.quitting == true }
        restart.interruptedAgents = { [weak model] in model?.agentsInterruptedByQuit.count ?? 0 }
        // Phone access, in builds that have it (#310). Off by default; while off it holds no listener or host service.
        NextSettingsWindow.shared.panes = AppExtensions.current.start(model!, AppVersion.version, restart)
        update.restart = { [weak self] in self?.restart.restartFromMac() }
        let primary = openWorkspace(primary: true)
        // The restored selection is the primary window's.
        primary.activate(model!, adopting: true); activeWorkspace = primary
        Shortcuts.shared.apply(model!.state.settings)
        installMenu()
        // After a restart from the phone, the window opens behind the others, so it doesn't
        // take the focus from someone working at the Mac.
        let behind = restartedBy.map { $0 != AppRestart.mac } ?? false
        WorkspaceLayout.restore(primary.window!) { [weak self] in if behind { self?.window?.orderBack(nil) } else { self?.showWorkspace() } }
        update.start()
        notifier = GoalNotifier(model: model!) { [weak self] in (self?.commands, self?.window) }
        // Remote hosts (Settings → Remote Hosts) start after the local host, from their caches.
        RemoteHosts.shared.onAdd = { [weak self] host in self?.notifier?.add(host) }
        RemoteHosts.shared.start(local: model!)
        GlobalHotkeyController.shared.onPress = { [weak self] in self?.toggleFromHotkey() }
        GlobalHotkeyController.shared.apply(model!.state.settings.hotkey)
        Task { await model?.discoverProjectsAsync(); model?.startMaintenance() }
        do {
            let socket = try ControlSocket(directory: base) { [weak model] request in
                await model?.handleControlRequest(request) ?? ["ok": false, "error": "ymux is closing"]
            }
            socket.start(); control = socket
        } catch { NSLog("ymux control socket unavailable: %@", error.localizedDescription) }
    }
    private func openWorkspace(primary: Bool) -> WorkspaceWindow {
        let workspace = WorkspaceWindow(primary: primary)
        let w = MouseGestureWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 900), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "ymux"; w.titleVisibility = .hidden; w.minSize = NSSize(width: 1080, height: 700); w.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: WorkspaceRoot(workspace: workspace, model: model!, terminals: terminals!, update: update))
        content.sceneBridgingOptions = [.toolbars, .title]
        // Navigation changes the content's ideal/maximum size. Only propagate its
        // minimum so opening a manager cannot shrink the user's workspace window.
        content.sizingOptions = [.minSize]
        w.contentView = content
        workspace.window = w; hostWindows[workspace.id] = w
        // Remembered pane layouts are one shared list, kept by the primary window.
        if primary { workspace.paneLayout = PaneLayoutKeeper(window: w) }
        workspace.commands.keyboard.install(window: w, model: model!, terminals: terminals!)
        workspace.commands.navigated = { [weak self] in self?.notifier?.refreshViewedGoal() }
        let center = NotificationCenter.default
        windowObservers[workspace.id] = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self, weak workspace] _ in
                MainActor.assumeIsolated { if let workspace { self?.activate(workspace) } }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self, weak workspace] _ in
                MainActor.assumeIsolated { if let workspace { self?.closed(workspace) } }
            },
        ]
        workspaces.append(workspace)
        return workspace
    }
    /// Another workspace window opens beside the current one, on Overview (#166).
    @objc func newWindow() {
        guard model != nil else { return }
        let frame = window?.isVisible == true ? window?.frame : nil
        let workspace = openWorkspace(primary: false)
        if let frame, let w = workspace.window { w.setFrame(frame, display: false); w.setFrameTopLeftPoint(w.cascadeTopLeft(from: NSPoint(x: frame.minX, y: frame.maxY))) }
        else { workspace.window?.center() }
        WindowPresentation.automatic.show(workspace.window, activateApp: true)
    }
    private func activate(_ workspace: WorkspaceWindow) {
        guard let model, activeWorkspace !== workspace, workspaces.contains(where: { $0 === workspace }) else { return }
        activeWorkspace?.deactivate(model)
        activeWorkspace = workspace
        workspace.activate(model)
    }
    /// Closing the last window only hides it, as before. Any other closed window
    /// goes away; if it was primary, the oldest remaining window takes over.
    private func closed(_ workspace: WorkspaceWindow) {
        terminals?.release(workspace.id)
        guard workspaces.count > 1, let model else { return }
        workspaces.removeAll { $0 === workspace }
        windowObservers.removeValue(forKey: workspace.id)?.forEach { NotificationCenter.default.removeObserver($0) }
        workspace.commands.keyboard.uninstall()
        if workspace.isPrimary, let next = workspaces.first {
            workspace.isPrimary = false; workspace.paneLayout?.stop(); workspace.paneLayout = nil
            if WorkspaceLayout.enabled { workspace.window?.setFrameAutosaveName("") }
            next.isPrimary = true
            if let w = next.window {
                if WorkspaceLayout.enabled { w.setFrameAutosaveName(WorkspaceLayout.windowName) }
                next.paneLayout = PaneLayoutKeeper(window: w)
            }
        }
        if activeWorkspace === workspace {
            workspace.deactivate(model); activeWorkspace = nil
            if let next = workspaces.first(where: { $0.window?.isKeyWindow == true }) ?? workspaces.first { activate(next) }
        }
        // Let AppKit finish closing before the window and its content go.
        let id = workspace.id
        DispatchQueue.main.async { [weak self] in self?.hostWindows[id]?.contentView = nil; self?.hostWindows[id] = nil }
    }
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Window", action: #selector(newWindow), keyEquivalent: "").target = self
        return menu
    }
    /// The highlight helpers stop with the app, even mid-job (#188 RV23-3).
    func applicationWillTerminate(_ notification: Notification) { ReviewHighlight.shutdown(); control?.stop() }
    @objc func showWorkspace() { WindowPresentation.automatic.show(window, activateApp: true) }
    /// The global hotkey (#139): from another app it brings ymux forward; with
    /// ymux in front and its window showing, it hides ymux, as xmux does.
    func toggleFromHotkey() {
        if NSApp.isActive, !NSApp.isHidden, window?.isVisible == true, window?.isMiniaturized == false { NSApp.hide(nil) }
        else {
            NSApp.unhide(nil); window?.deminiaturize(nil)
            // As in xmux: activating the app itself, which works from a background hotkey.
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            WindowPresentation.userInitiated.show(window, activateApp: true)
        }
    }
    @objc func showAbout() {
        guard !WindowPresentation.staysBehind || NSApp.isActive else { return }
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationIcon: NSApp.applicationIconImage as Any,
            .applicationName: AppVersion.name,
            .applicationVersion: "\(AppVersion.version) (build \(AppVersion.build))",
            .version: "\(AppVersion.channel) · \(AppVersion.commit)",
            .credits: NSAttributedString(string: "A workspace for your coding agents.\nhttps://github.com/yixunx/ymux")
        ])
    }
    @objc func showSettings() { showSettings(nil) }
    func showSettings(_ page: SettingsTab?) {
        let presentation: WindowPresentation = NSApp.isActive ? .userInitiated : .automatic
        if let model { NextSettingsWindow.shared.show(model: model, tab: page, presentation: presentation) }
    }
    @objc func showQuickSwitcher() {
        guard let window, let model else { return }
        let keyboard = commands.keyboard
        quickSwitcher.show(parent: window, model: model, recent: keyboard.recents.items, current: WorkspaceKeyboard.targetID(commands.destination)) { [weak self] target in
            self?.commands.send(.openTarget(target))
        }
    }
    @objc func showManager() {
        showWorkspace()
        // Beside the page, which stays as it is (#398).
        if model?.view.topManager != nil { commands.send(.goalManagerPanel) }
        else { commands.createRole = "manager" }
    }
    @objc func reconnectCodex() { model?.perform { [weak self] in try await self?.model?.connect() } }
    @objc func newGoal() { showWorkspace(); model?.ui.openNewGoal() }
    @objc func newManager() { showWorkspace(); commands.createRole = "manager" }
    @objc func newWorker() { showWorkspace(); commands.createRole = "worker" }
    @objc func findInTerminal(_ sender: Any?) { routeFind(.open, action: .showFindInterface) }
    @objc func findNextInTerminal(_ sender: Any?) { routeFind(.next, action: .nextMatch) }
    @objc func findPreviousInTerminal(_ sender: Any?) { routeFind(.previous, action: .previousMatch) }
    private func routeFind(_ operation: DiscussionFindOperation, action: NSTextFinder.Action) {
        if !ReviewFileTextView.find(action, in: NSApp.keyWindow ?? window) {
            NotificationCenter.default.post(name: .discussionFind, object: operation)
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(runCommand(_:)) { return validateCommand(item) }
        switch item.action {
        case #selector(newManager), #selector(newWorker): return model?.view.canStartAnyWork == true
        case #selector(showManager): return model?.view.topManager != nil
        case #selector(reconnectCodex):
            item.title = model?.view.host.codexInstanceID == nil ? "Start Codex" : "Reconnect Codex"
            return model?.view.isConnecting == false
        default: return true
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // A Dock click activates ymux through macOS. A background `open -g` can
        // also send a reopen event, so keep an inactive instance behind.
        if WindowPresentation.staysBehind {
            if sender.isActive { WindowPresentation.userInitiated.show(window) }
            else if !flag { WindowPresentation.automatic.show(window) }
            return false
        }
        showWorkspace(); return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !quitting else { return .terminateLater }
        // A Done that can still be undone in Inbox mode is saved before anything else stops.
        InboxController.flushAll()
        // Sessions only waiting for messages have no work to lose, so they don't ask, but
        // their turns are still interrupted. Claude Code sessions are interrupted whether or
        // not Codex is connected (#311).
        let plan = model.quitPlan
        // A restart from the phone asked there (#289); it quits as the question's quit
        // button would, with no question on the Mac that nobody may be there to answer.
        let remote = restart.isRemote
        let confirm = WindowPresentation.shouldConfirmQuit(remote: remote)
        if let question = plan.question, WindowPresentation.staysBehind {
            NSLog("ymux background quit: %@. Proceeding without prompting.", question.title)
        }
        if let question = plan.question, confirm {
            let alert = NSAlert()
            alert.messageText = question.title
            alert.informativeText = question.text
            alert.addButton(withTitle: "Keep running")
            alert.addButton(withTitle: question.confirm)
            guard alert.runModal() == .alertSecondButtonReturn else { restart.cancel(); return .terminateCancel }
        }
        let interrupt = plan.interrupt
        quitting = true
        model.stopMaintenance()
        Task {
            do {
                if interrupt { try await model.interruptForQuit(skippingDisconnectedCodex: true) }
                try model.recordQuit()
                model.flushSaves()
                self.terminals?.releaseAllForQuit()
                if !model.state.sessions.contains(where: { model.externalTerminalIsOpen($0.id) }) { try model.host.stopOwned() }
            } catch {
                if remote { RestartLog.append("quit went on although the shutdown wasn't confirmed: \(error.localizedDescription)", to: self.restart.log) }
                let alert = NSAlert(); alert.messageText = "Shutdown could not be confirmed"
                alert.informativeText = "\(error.localizedDescription)\n\nYou can still quit ymux. Work may continue if its service cannot be stopped. Quitting does not delete conversations. Reconnect and inspect uncertain outcomes before resending work."
                alert.addButton(withTitle: "Keep running"); alert.addButton(withTitle: "Quit anyway")
                if WindowPresentation.staysBehind { NSLog("ymux background quit: shutdown unconfirmed. Saving and quitting anyway.") }
                guard !confirm || alert.runModal() == .alertSecondButtonReturn else {
                    self.restart.cancel()
                    self.terminals?.closeAbandoned()
                    self.quitting = false; model.startMaintenance(); sender.reply(toApplicationShouldTerminate: false); return
                }
                try? model.recordQuit()
                model.flushSaves()
                self.terminals?.releaseAllForQuit()
                if !model.state.sessions.contains(where: { model.externalTerminalIsOpen($0.id) }) { try? model.host.stopOwned() }
            }
            model.client.disconnect()
            model.flushSaves()
            await RemoteHosts.shared.saveAll()
            // Everything is saved. If AppKit's own termination stalls, exit
            // anyway rather than leave a window the user must force quit (#208).
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { _exit(0) }
            // A restart: start the relauncher, which opens the app again once this process exits.
            self.restart.relaunchIfRequested()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

}

struct CreationRole: Identifiable { var value: String; var id: String { value } }
/// A live agent question or approval. ⇧⌘J focuses its first option; ↑/↓ choose
/// and ↩ submits.
struct AttentionView: View {
    @LiveModel var model: any WorkspaceHost
    let request: Attention
    @Environment(\.workspaceKeyboard) private var keyboard
    @Environment(\.workspaceTheme) private var theme
    @State private var answers: [String: String] = [:]
    @State private var sent = false
    @State private var choice = 0
    @FocusState private var focused: Bool
    private struct Choice { let label: String; let question: String? }
    private var questions: [Object] { request.params["questions"] as? [Object] ?? [] }
    /// The options ↑/↓ move between, in screen order.
    private var choices: [Choice] {
        switch request.method {
        case "item/tool/requestUserInput":
            return questions.flatMap { q in (q["options"] as? [Object] ?? []).map { Choice(label: string($0["label"]), question: string(q["id"])) } }
        case "item/commandExecution/requestApproval": return [Choice(label: "Approve once", question: nil), Choice(label: "Decline", question: nil)]
        case "item/fileChange/requestApproval": return [Choice(label: "Decline", question: nil)]
        case "item/permissions/requestApproval": return [Choice(label: "Decline permissions", question: nil)]
        default: return []
        }
    }
    var body: some View {
        if request.method == "agy/requestPermission" {
            ApprovalCardView(model: model, request: request, showViewAgent: false)
        } else {
            standardBody
        }
    }
    @ViewBuilder
    private var standardBody: some View {
        let choices = self.choices
        VStack(alignment: .leading, spacing: 10) {
            Label(request.title, systemImage: "exclamationmark.bubble.fill").font(.headline).foregroundStyle(theme.attentionColor)
            if request.method == "item/tool/requestUserInput" {
                ForEach(Array(questions.enumerated()), id: \.offset) { _, q in
                    let id = string(q["id"])
                    Text(string(q["question"])).font(.callout)
                    if let options = q["options"] as? [Object] { ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                        let label = string(o["label"])
                        Button(label) { answers[id] = label }.font(.caption)
                            .modifier(ChoiceHighlight(on: isHighlighted(id, label, choices)))
                    } }
                    TextField("Answer", text: Binding(get: { answers[id] ?? "" }, set: { answers[id] = $0 })).textFieldStyle(.roundedBorder)
                }
                Button(sent ? "Sent; awaiting confirmation" : "Submit answers") { submitAnswers() }
                    .disabled(sent || !allAnswered)
            } else if request.method == "item/commandExecution/requestApproval" {
                Text(string(request.params["reason"])).font(.callout)
                Text(jsonText(request.params)).font(.caption.monospaced()).textSelection(.enabled)
                HStack {
                    Button("Approve once") { reply(["decision": "accept"]) }.modifier(ChoiceHighlight(on: isHighlighted(nil, "Approve once", choices)))
                    Button("Decline") { reply(["decision": "decline"]) }.modifier(ChoiceHighlight(on: isHighlighted(nil, "Decline", choices)))
                }.disabled(sent)
            } else if request.method == "item/fileChange/requestApproval" {
                Text("Review the full file diff in the Codex terminal before approving.").font(.callout)
                Text(string(request.params["reason"])).font(.caption)
                Button("Decline") { reply(["decision": "decline"]) }.disabled(sent).modifier(ChoiceHighlight(on: isHighlighted(nil, "Decline", choices)))
            } else if request.method == "item/permissions/requestApproval" {
                Text(jsonText(request.params["permissions"] ?? [:])).font(.caption.monospaced()).textSelection(.enabled)
                Button("Decline permissions") { reply(["permissions": [:], "scope": "turn"]) }.disabled(sent).modifier(ChoiceHighlight(on: isHighlighted(nil, "Decline permissions", choices)))
                Text("For granting this permission shape, use the Codex terminal.").font(.caption)
            } else if request.method == "agy/connectionFailed" {
                Text(string(request.params["message"])).font(.callout).textSelection(.enabled)
            } else {
                Text("Open the session terminal to handle this request.").font(.caption)
                // Pi sends the dialog title or tool. Antigravity sends a filtered preview.
                let hasPreview = request.method.hasPrefix("pi/") || request.method.hasPrefix("agy/")
                Text(verbatim: hasPreview ? (request.params["tool"] as? String ?? request.method) : request.method).font(.caption.monospaced())
            }
            if focused && !choices.isEmpty { Text("↑↓ choose · ↩ submit").font(.caption2).foregroundStyle(.secondary) }
        }.padding(14).background(theme.attentionColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(focused ? 0.85 : 0), lineWidth: 2))
        .focusable(!choices.isEmpty && !sent)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.return) { activate(); return .handled }
        .onAppear { takePendingFocus() }
        .onReceive(NotificationCenter.default.publisher(for: .focusAttention)) { note in if note.object as? String == request.id { takePendingFocus() } }
        .onChange(of: focused) { _, value in keyboard?.noteSoftFocus(.agent, value) }
    }
    private var allAnswered: Bool { !questions.contains { (answers[string($0["id"])] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
    private func isHighlighted(_ question: String?, _ label: String, _ choices: [Choice]) -> Bool {
        focused && choices.indices.contains(choice) && choices[choice].label == label && choices[choice].question == question
    }
    private func takePendingFocus() {
        guard keyboard?.pendingAttention == request.id else { return }
        keyboard?.pendingAttention = nil
        choice = 0
        DispatchQueue.main.async { focused = true }
    }
    private func move(_ step: Int) { let count = choices.count; guard count > 0 else { return }; choice = (choice + step + count) % count }
    private func activate() {
        let choices = self.choices
        guard !sent, choices.indices.contains(choice) else { return }
        let picked = choices[choice]
        switch request.method {
        case "item/tool/requestUserInput":
            guard let question = picked.question else { return }
            answers[question] = picked.label
            if allAnswered { submitAnswers() }
            else if let next = choices.firstIndex(where: { ($0.question.flatMap { answers[$0] } ?? "").isEmpty }) { choice = next }
        case "item/commandExecution/requestApproval": reply(["decision": picked.label == "Approve once" ? "accept" : "decline"])
        case "item/fileChange/requestApproval": reply(["decision": "decline"])
        case "item/permissions/requestApproval": reply(["permissions": [:], "scope": "turn"])
        default: break
        }
    }
    private func submitAnswers() {
        guard !sent, allAnswered else { return }
        let response = answers.mapValues { ["answers": [$0]] }
        model.ui.perform { try await model.answer(request, response: ["answers": response]); sent = true }
    }
    private func reply(_ response: Object) { model.ui.perform { try await model.answer(request, response: response); sent = true } }
}
/// The option ↑/↓ has selected.
private struct ChoiceHighlight: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content.padding(2).background(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: on ? 2 : 0))
    }
}

struct NewSessionView: View {
    @ObservedObject var model: Coordinator
    private var workspaceView: WorkspaceView { model.view }
    let manager: Bool
    @Environment(\.dismiss) var dismiss
    @State private var project = ""
    @State private var workspace = ""
    @State private var title = ""
    @State private var readOnly = false
    @State private var creating = false
    @State private var parent = ""
    @State private var modelSelection = ""
    @State private var failure: String?
    @Environment(\.workspaceTheme) private var theme
    private var selectedChoice: ModelChoice? {
        modelSelection.isEmpty ? workspaceView.defaultModelChoice : workspaceView.availableModelChoices.first { $0.id == modelSelection }
    }
    private var providerReady: Bool {
        selectedChoice.map { workspaceView.canStartWork(provider: $0.provider) } ?? workspaceView.canStartNewWork
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(manager ? (workspaceView.topManager == nil ? "Create your goal manager" : "Create a middle manager") : "Create a worker").font(.title2.bold())
            if manager { Text("Its home is a meta project. It can discover, create, and manage projects and workers across the entire catalog.").foregroundStyle(.secondary) }
            ProjectCatalogStatus(model: model)
            LabeledContent(manager ? "Home project" : "Project") { ProjectChoiceButton(model: model, selection: $project) }
            if workspaceView.topManager != nil {
                Picker("Reports to", selection: $parent) { ForEach(workspaceView.state.sessions.filter { $0.manager && !$0.archived }) { Text($0.title).tag($0.id) } }
            }
            TextField("Session title", text: $title).textFieldStyle(.roundedBorder)
            Picker("Workspace", selection: $workspace) {
                if let p = workspaceView.projects.first(where: { $0.id == project }) { Text("Project notes: \(p.name)").tag(p.path); ForEach(p.workspaces, id: \.self) { Text($0).tag($0) } }
            }
            ModelChoicePicker(model: model, selection: $modelSelection, readOnly: readOnly)
            Toggle("Read-only workspace (optional)", isOn: $readOnly)
            Text("Agents can edit files in their workspace by default. Enable read-only for an inspection-only session.").font(.caption).foregroundStyle(.secondary)
            if !providerReady {
                Text("\(selectedChoice?.provider.title ?? "The default provider") isn't connected. Choose an available model above or connect it.")
                    .font(.caption).foregroundStyle(theme.attentionColor)
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(theme.dangerColor).textSelection(.enabled)
            }
            HStack { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Spacer(); Button(creating ? "Creating…" : "Create") {
                creating = true; failure = nil
                Task {
                    defer { creating = false }
                    do {
                        _ = try await model.createSession(projectID: project, title: title, workspace: workspace, manager: manager, readOnly: readOnly, parentID: parent.isEmpty ? nil : parent, modelChoice: model.view.availableModelChoices.first { $0.id == modelSelection })
                        dismiss()
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }.keyboardShortcut(.defaultAction).disabled(creating || !providerReady || model.view.discoveringProjects || !workspaceView.projects.contains(where: { $0.id == project }) || workspace.isEmpty || title.isEmpty || (!modelSelection.isEmpty && !model.view.availableModelChoices.contains { $0.id == modelSelection })) }
        }.padding(28).frame(width: 530)
        .onAppear {
            reconcileProject()
            title = manager ? "Goal manager" : "Worker"
            parent = workspaceView.topManager?.id ?? ""
            if modelSelection.isEmpty && !workspaceView.canStartNewWork,
               let ready = workspaceView.availableModelChoices.first(where: { workspaceView.canStartWork(provider: $0.provider) }) {
                modelSelection = ready.id
            }
        }
        .task { await model.discoverProjectsAsync() }
        .onChange(of: workspaceView.projects) { _, _ in if !model.view.discoveringProjects { reconcileProject() } }
        .onChange(of: model.view.discoveringProjects) { _, loading in if !loading { reconcileProject() } }
        .onChange(of: project) { _, p in workspace = p }
    }
    private func reconcileProject() {
        project = ProjectCatalog.selection(current: project, preferred: manager ? workspaceView.state.settings.metaProject : model.ui.selected?.projectID ?? "", projects: workspaceView.activeProjects + workspaceView.archivedCatalogProjects)
        if let p = workspaceView.projects.first(where: { $0.id == project }), workspace != p.path && !p.workspaces.contains(workspace) { workspace = p.path }
        if project.isEmpty { workspace = "" }
    }
}
struct ProjectCatalogStatus: View {
    @ObservedObject var model: Coordinator
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Projects are the immediate subfolders of your projects folder:").font(.caption)
            Text(workspaceView.state.settings.projectRoot).font(.caption).textSelection(.enabled).lineLimit(3)
            if model.view.discoveringProjects { ProgressView("Loading projects…").controlSize(.small) }
            else if let error = model.view.projectDiscoveryError { Text(error).font(.caption).foregroundStyle(theme.attentionColor) }
            else if workspaceView.projects.isEmpty { Text("No projects yet. Create a home project here, or start a goal and its lead agent creates one.").font(.caption).foregroundStyle(theme.attentionColor)
                Button("Create a Home Project") { model.ui.perform { _ = try model.createHomeProject() } }
            }
            else { Text("\(workspaceView.projects.count) projects found").font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("Choose Folder…") { chooseProjectRoot(model) }
                Button("Refresh projects") { Task { await model.discoverProjectsAsync() } }.disabled(model.view.discoveringProjects)
            }
        }
    }
}
@MainActor func chooseProjectRoot(_ model: Coordinator) {
    let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
    panel.message = "Choose a folder for your projects. An empty folder works: each project is a subfolder inside it."
    if panel.runModal() == .OK, let url = panel.url { model.state.settings.projectRoot = url.path; model.saveUI(); Task { await model.discoverProjectsAsync() } }
}
/// `ymux --message-manager <text>` (or `-` / no text to read standard input):
/// sends the text to the goal manager of the running app that uses the same data
/// directory, without bringing ymux forward (#218).
enum ControlCommand {
    static func messageManager(_ arguments: [String]) -> Int32 {
        var arguments = arguments
        var request: Object = ["command": "message-manager"]
        if arguments.first == "--conversation" {
            guard arguments.count >= 2 else { fputs("Missing conversation ID\n", stderr); return 64 }
            request["conversationID"] = arguments[1]
            arguments.removeFirst(2)
        }
        var text = arguments.joined(separator: " ")
        if arguments.isEmpty || arguments == ["-"] {
            text = (String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fputs("Usage: ymux --message-manager [--conversation ID] <text>   (or pipe the text in)\n", stderr); return 64
        }
        do {
            request["text"] = text
            let reply = try ControlSocket.request(request, directory: AppData.directory)
            guard reply["ok"] as? Bool == true else { fputs((reply["error"] as? String ?? "ymux refused the message") + "\n", stderr); return 1 }
            print(reply["result"] as? String == "steered" ? "Sent to the goal manager while it works." : "Sent to the goal manager.")
            return 0
        } catch {
            fputs(error.localizedDescription + "\n", stderr); return 69
        }
    }
}
enum AppData {
    static var directory: URL { ProcessInfo.processInfo.environment["YMUX_DATA_DIR"].map { URL(fileURLWithPath: $0) } ?? channelDirectory }
    /// The channel's fixed data directory, which the installer also uses, regardless of YMUX_DATA_DIR.
    static var channelDirectory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support").appendingPathComponent(Bundle.main.object(forInfoDictionaryKey: "YmuxDataDirectory") as? String ?? "ymux") }
}

func managerDraftKey(_ id: String) -> String { "managerComposerDraft." + id }
