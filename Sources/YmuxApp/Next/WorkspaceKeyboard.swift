import SwiftUI
import AppKit
import Combine
import WebKit
import YmuxCore
import YmuxCanvas
import YmuxMac

/// The five focus regions (⌘1–⌘5) plus the reply box (⌘R).
enum FocusRegion: String, CaseIterable { case sidebar, discussion, canvas, artifacts, review, agent, reply }

/// Requests from the menu bar and keyboard to the workspace view, which owns
/// the navigation state (destination, tab, panels).
enum WorkspaceAction {
    case focus(FocusRegion)
    case openTarget(NavigationTarget)
    /// A goal's notification was opened; the entry it was for (older ones don't say).
    case openNotification(goalID: String, entryID: String?)
    case history(forward: Bool)
    case needsYou(forward: Bool)
    case toggleSidebar, toggleInspector
    case askAside
    case newQuickChat(host: String?, project: String?), renameQuickChat(host: String?, id: String)
    case goalManagerPage, newManagerConversation, managerInPanel(String), renameManager(String)
    /// Shows the goal manager in the agent panel, beside the page (#398).
    case goalManagerPanel
    /// Enters or leaves Inbox mode (#376); snoozes its current goal.
    case inboxToggle, inboxSnooze
    /// Marks the review the window shows done (#309) and goes to its goal.
    case reviewDone
    /// Hides the review the window shows from the sidebar and goes to its goal's Reviews tab,
    /// or shows a hidden one there again and stays (#323).
    case reviewHide

    @MainActor static func newQuickChat(on host: any WorkspaceHost, chat: Session?) -> Self? {
        guard chat != nil || host.view.quickChatProject != nil else { return nil }
        return .newQuickChat(host: (host as? RemoteHost)?.config.id, project: chat?.projectID)
    }
}

/// One entry in back/forward history (#190): the destination, a goal's tab, and
/// on a review (#309) the guide and what it shows (Summary, a step, Comments, …).
struct NavigationPlace: Equatable {
    struct Review: Equatable { var guideID: String; var view: ReviewView }
    var destination: Destination?
    var tab: GoalTab?
    var review: Review?
    var inboxItem: InboxItem?
    init(_ destination: Destination?, tab: GoalTab? = nil, review: Review? = nil) {
        self.destination = destination; self.tab = tab; self.review = review
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.destination == rhs.destination && lhs.tab == rhs.tab && lhs.review == rhs.review && lhs.inboxItem?.id == rhs.inboxItem?.id
    }
    var withoutInboxItem: Self { Self(destination, tab: tab, review: review) }

    /// Where a goal's tab, or a review, leads (keyboard focus after going back or forward).
    var region: FocusRegion {
        if case .review = destination { return .review }
        switch tab {
        case .canvas: return .canvas
        case .artifacts: return .artifacts
        default: return destination == .overview ? .canvas : .discussion
        }
    }
}

enum WorkspacePane { case sidebar, main, agent }

/// Both the page and the Goal manager panel have a reply box. Keep the pane
/// alongside the region so moving between the two also updates the indicator.
struct WorkspaceFocus: Equatable {
    let region: FocusRegion
    let pane: WorkspacePane

    init(_ region: FocusRegion, insideAgent: Bool) {
        self.region = region
        pane = switch region {
        case .sidebar: .sidebar
        case .agent: .agent
        case .reply: insideAgent ? .agent : .main
        case .discussion, .canvas, .artifacts, .review: .main
        }
    }
}

/// The focused region, observed by the outline overlays and feed activity indicators.
@MainActor final class FocusRegionState: ObservableObject {
    @Published fileprivate(set) var focus: WorkspaceFocus?
    var region: FocusRegion? { focus?.region }
}

/// The active panel owns a short detour within the current workspace page.
/// Its identity doubles as the token when a panel is replaced.
@MainActor protocol WorkspaceLocalHistory: AnyObject {
    func canGo(forward: Bool) -> Bool
    func move(forward: Bool)
    func dismiss()
}

/// Keyboard-only navigation for the workspace window: focus regions and their
/// outline, back/forward history, recents for ⌘P and the ⇧⌘J cursor. Focus moves
/// through AppKit's first responder, so it works the same from a terminal, a
/// web view or a text editor.
@MainActor final class WorkspaceKeyboard {
    let state = FocusRegionState()
    private(set) weak var window: NSWindow?
    private(set) weak var model: (any WorkspaceHost)?
    private(set) weak var terminals: TerminalPool?
    var history = WorkspaceHistory<NavigationPlace>()
    weak var localHistory: (any WorkspaceLocalHistory)?

    func moveLocally(forward: Bool) -> Bool {
        guard let localHistory, localHistory.canGo(forward: forward) else { return false }
        localHistory.move(forward: forward)
        return true
    }

    func clearLocalHistory(owner: (any WorkspaceLocalHistory)? = nil) {
        guard let target = owner ?? localHistory else { return }
        target.dismiss()
        if localHistory === target { localHistory = nil }
    }

    var currentInboxItem: (() -> InboxItem?)?
    var recents = RecentList()
    /// ⇧⌘J's last stop, for when the window shows something other than a goal.
    var needsYouAnchor: String?
    /// The rows that needed you when you got to the current goal, so ⇧⌘J can move on
    /// from its place after you answer it and it leaves the list.
    var needsYouRows: [String] = []
    /// The region to return to when Esc leaves the reply box.
    private(set) var previousRegion: FocusRegion?
    /// An agent question/approval to focus once its view appears (⇧⌘J).
    var pendingAttention: String?
    private var anchors: [Weak<RegionAnchorView>] = []
    private var monitor: Any?
    private var responderObservation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []
    private var focusGeneration = 0
    /// Delivers actions to the workspace view (set by `WorkspaceCommands`).
    var send: ((WorkspaceAction) -> Void)?
    /// Esc outside text, terminals and sheets leaves Inbox mode (#376); true when it did.
    var escape: (() -> Bool)?
    /// The page has a reply box that ⌘R shows before focusing it (the manager's Routing tab, #345).
    var revealsReply: (() -> Bool)?
    func perform(_ action: WorkspaceAction) { send?(action) }

    private static var installed: [Weak<WorkspaceKeyboard>] = []
    /// The key window is this workspace window or one of its sheets, popovers or
    /// panels. Another app window (Settings) belongs to the oldest workspace's.
    private var handlesKeyWindow: Bool {
        let keyboards = Self.installed.compactMap(\.value)
        var candidate = NSApp.keyWindow
        while let current = candidate {
            if let owner = keyboards.first(where: { $0.window === current }) { return owner === self }
            candidate = current.sheetParent ?? current.parent
        }
        return keyboards.first === self
    }
    func install(window: NSWindow, model: any WorkspaceHost, terminals: TerminalPool) {
        self.window = window; self.model = model; self.terminals = terminals
        (window as? MouseGestureWindow)?.prefersMainMenu = Shortcuts.prefersMainMenu
        Self.installed.removeAll { $0.value == nil || $0.value === self }; Self.installed.append(Weak(self))
        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshRegion() }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshRegion() }
            })
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .otherMouseDown, .swipe]) { [weak self] event in
            // Local monitors run on the main thread.
            guard let self else { return event }
            return self.handle(event)
        }
    }

    /// Stops watching a window that closed for good.
    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        Self.installed.removeAll { $0.value == nil || $0.value === self }
        monitor = nil; responderObservation = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers = []
    }

    // MARK: Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, window.attachedSheet == nil else { return event }
        // A click can itself make this window key. Let the clicked control take
        // first responder normally, then resolve clicks on non-focusable content.
        if event.type == .leftMouseDown {
            let point = event.locationInWindow, generation = focusGeneration
            DispatchQueue.main.async { [weak self] in
                // A control that explicitly navigated or focused another region wins.
                guard let self, self.focusGeneration == generation else { return }
                self.focusClickedPane(at: point)
            }
            return event
        }
        guard handlesKeyWindow else { return event }
        let forward: Bool?
        switch event.type {
        case .keyDown:
            if let dictated = dictationPaste(event, in: window) { return dictated }
            // ⌘← / ⌘→ go back and forward unless they move the cursor in text (#190).
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 53, flags.isEmpty, !Self.isTyping(in: window), !(window.firstResponder is ReviewWKWebView) {
                let discussion = window.firstResponder as? ReadOnlyWebView
                if escape?() == true { discussion?.clearHighlight(); return nil }
            }
            guard !flags.isDisjoint(with: [.command, .control, .function]) else { return event }
            forward = Shortcuts.matches(event, .backArrow) ? false : Shortcuts.matches(event, .forwardArrow) ? true : nil
            guard forward != nil, !Self.isTyping(in: window) else { return event }
        // Browser-style mouse buttons (#190) and navigation swipes (#231).
        case .otherMouseDown: forward = BackForwardGesture.mouseButton(event.buttonNumber)
        case .swipe: forward = BackForwardGesture.swipe(deltaX: Double(event.deltaX))
        default: return event
        }
        guard let forward else { return event }
        perform(.history(forward: forward))
        return nil
    }

    // MARK: Dictation (#428)

    /// A dictation app's ⌘V: nil when the ⌘V isn't one (the keyboard's own, or another app's),
    /// otherwise the event to pass on, `.some(nil)` when it's taken. See `DictationPaste`.
    private func dictationPaste(_ event: NSEvent, in window: NSWindow) -> NSEvent?? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard DictationPaste.isPaste(keyCode: event.keyCode, character: event.charactersIgnoringModifiers, command: flags.contains(.command),
                                     shift: flags.contains(.shift), option: flags.contains(.option), control: flags.contains(.control)),
              let settings = model?.view.state.settings, let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID), source > 0 else { return nil }
        let bundleID = NSRunningApplication(processIdentifier: pid_t(truncatingIfNeeded: source))?.bundleIdentifier
        guard DictationPaste.isDictationApp(sourcePID: source, ownPID: getpid(), bundleID: bundleID, apps: settings.dictationAppIDs) else { return nil }
        let replyBox = anchorViews(.reply).first
        let canRevealReply = revealsReply?() == true
        // On Routing, the manager's composer is mounted with a zero-height anchor.
        let sendDictation = replyBox?.sendDictation ?? (canRevealReply ? anchors.lazy.compactMap(\.value).first {
            $0.window === window && $0.region == .reply && $0.bounds.height <= 1
        }?.sendDictation : nil)
        let outcome = DictationPaste.outcome(focus: dictationFocus(in: window), pageHasReplyBox: replyBox != nil || canRevealReply,
                                            sends: settings.sendsDictatedText)
        switch outcome {
        case .pasteAsUsual: return .some(event)
        case .pasteThenSend:
            // The paste goes in as usual while this event is handled; the box sends after it.
            let editor = window.firstResponder as? AttachmentTextView
            DispatchQueue.main.async { DictationDelivery(editor: editor, text: nil).post() }
            return .some(event)
        case .sendDirectly:
            guard let sendDictation, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return .some(event) }
            sendDictation(text)
            return .some(nil)
        case .insertInReplyBox:
            // Read it now: the app may put the clipboard back before the box has focus.
            guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return .some(event) }
            perform(.focus(.reply))
            deliverDictation(text, until: Date().addingTimeInterval(2))
            return .some(nil)
        }
    }
    private func dictationFocus(in window: NSWindow) -> DictationPaste.Focus {
        if replyBoxFocused, (window.firstResponder as? AttachmentTextView)?.isEditable == true { return .replyBox }
        // An inline app's web view may have a text field of its own.
        if Self.isTyping(in: window) || Self.inInlineApp(window.firstResponder) { return .otherTextInput }
        return .noTextInput
    }
    /// Once ⌘R's focus has reached the reply box, its composer takes the text. A box that never
    /// gets focus (a Markdown preview shown instead of the editor) leaves the text on the
    /// clipboard and says so.
    private func deliverDictation(_ text: String, until deadline: Date) {
        guard let window else { return }
        if replyBoxFocused, let editor = window.firstResponder as? AttachmentTextView, editor.isEditable {
            DictationDelivery(editor: editor, text: text).post()
            return
        }
        guard Date() < deadline else {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            model?.ui.errorMessage = "The dictated text couldn't go in the reply box. It's on the clipboard."
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.deliverDictation(text, until: deadline)
        }
    }

    /// Keep dictation inside the app when one of its fields has focus.
    private static func inInlineApp(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view { if current is InlineAppPanelView { return true }; view = current.superview }
        return false
    }
    /// Whether focus is in an editable text view, terminal or Review comment box.
    private static func isTyping(in window: NSWindow) -> Bool {
        switch window.firstResponder {
        case let text as NSTextView: return text.isEditable
        case let terminal as EmbeddedTerminalView: return terminal.canType()
        case let web as ReviewWKWebView: return web.editingText
        default: return false
        }
    }

    // MARK: Regions

    func register(_ anchor: RegionAnchorView) {
        anchors.removeAll { $0.value == nil || $0.value === anchor }
        anchors.append(Weak(anchor))
    }

    /// Live anchors for a region in the workspace window, largest first.
    private func anchorViews(_ region: FocusRegion) -> [RegionAnchorView] {
        anchors.compactMap(\.value).filter { $0.region == region && $0.window === window && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 1 && $0.bounds.height > 1 }
            .sorted { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
    }
    func anchorRect(_ region: FocusRegion) -> NSRect? { anchorViews(region).first.map { $0.convert($0.bounds, to: nil) } }

    /// Whether typing goes to the reply box. Unlike `state.region`, it doesn't
    /// need the window to be key.
    var replyBoxFocused: Bool { (window?.firstResponder as? NSView).flatMap { region(of: $0) } == .reply }

    /// Menu actions can run before the deferred first-responder observer.
    private var liveFocus: WorkspaceFocus? {
        guard let view = responderView else { return nil }
        let hosting = String(describing: type(of: view)).contains("HostingView")
        guard let region = hosting && softRegion != nil ? softRegion : region(of: view) else { return nil }
        return WorkspaceFocus(region, insideAgent: region == .reply && anchorRect(.agent)?.contains(centre(of: view)) == true)
    }

    var agentPanelFocused: Bool { liveFocus?.pane == .agent }

    /// SwiftUI labels, tool groups and empty space leave the old responder
    /// (often a WebKit page in another pane) in place. Give the pane itself
    /// focus without redirecting typing into a composer.
    func focusClickedPane(at point: NSPoint) {
        guard let window, window.attachedSheet == nil else { return }
        let panel = anchorViews(.agent).first
        let target: RegionAnchorView?
        if let panel, panel.convert(panel.bounds, to: nil).contains(point) {
            guard !agentPanelFocused else { return }
            target = panel
        } else {
            guard agentPanelFocused else { return }
            target = anchors.compactMap(\.value).first {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.region != .reply
                    && $0.convert($0.bounds, to: nil).contains(point)
            }
        }
        guard let target else { return }
        cancelFocus()
        window.makeFirstResponder(target)
        refreshRegion()
    }

    /// The terminal and its search field normally take these selectors in
    /// the responder chain. A click in the header can leave the panel itself
    /// focused instead. A feed filters in place and has no next/previous match.
    func routeFind(_ operation: DiscussionFindOperation, in keyWindow: NSWindow?) {
        guard let window, window === keyWindow else { return }
        if !agentPanelFocused {
            NotificationCenter.default.post(name: .discussionFind, object: operation)
        } else if let terminal = agentTerminal {
            switch operation {
            case .open: terminal.findInTerminal(nil)
            case .next: terminal.findNextInTerminal(nil)
            case .previous: terminal.findPreviousInTerminal(nil)
            }
        } else if operation == .open {
            NotificationCenter.default.post(name: .agentFind, object: self)
        }
    }

    private var agentTerminal: EmbeddedTerminalView? {
        guard let root = window?.contentView, let panel = anchorRect(.agent) else { return nil }
        return Self.descendants(root).lazy.compactMap { $0 as? EmbeddedTerminalView }.first {
            !$0.isHiddenOrHasHiddenAncestor && panel.contains(self.centre(of: $0))
        }
    }

    private var responderView: NSView? {
        let view = window?.firstResponder as? NSView
        if let editor = view as? NSTextView, editor.isFieldEditor, let owner = editor.delegate as? NSView { return owner }
        return view
    }

    private func centre(of view: NSView) -> NSPoint {
        // A non-clipping AppKit view's visibleRect can extend past its own bounds.
        let visible = view.visibleRect.intersection(view.bounds)
        let rect = view.convert(visible.isEmpty ? view.bounds : visible, to: nil)
        return NSPoint(x: rect.midX, y: rect.midY)
    }

    /// Which region a view belongs to: the smallest anchor containing its centre.
    func region(of view: NSView) -> FocusRegion? {
        guard let window, view.window === window else { return nil }
        let centre = centre(of: view)
        return anchors.compactMap(\.value)
            .filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: nil).contains(centre) }
            .min { a, b in
                let (x, y) = (a.bounds.width * a.bounds.height, b.bounds.width * b.bounds.height)
                // Equal extents: the specific region wins over the page (Discussion).
                return abs(x - y) < 1 ? b.region == .discussion && a.region != .discussion : x < y
            }?.region
    }

    /// A SwiftUI-focused view (one with no AppKit responder of its own) reports
    /// its region here, because the window's first responder is then the hosting view.
    private var softRegion: FocusRegion?
    func noteSoftFocus(_ region: FocusRegion, _ focused: Bool) {
        if focused { softRegion = region } else if softRegion == region { softRegion = nil }
        DispatchQueue.main.async { self.refreshRegion() }
    }

    func refreshRegion() {
        let focus = window?.isKeyWindow == true ? liveFocus : nil
        if focus != state.focus {
            if focus?.region == .reply, let current = state.region, current != .reply { previousRegion = current }
            state.focus = focus
        }
    }

    // MARK: Focus

    func bringForward() {
        guard let window else { return }
        guard WindowPresentation.automatic.allowsKeyWindow() else {
            if !window.isVisible { window.orderBack(nil) }
            return
        }
        if !window.isVisible || !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Moves keyboard focus into a region, retrying briefly while a newly
    /// opened page or panel is laid out.
    func focus(_ region: FocusRegion) {
        focusGeneration += 1
        if region == .reply, let current = state.region, current != .reply { previousRegion = current }
        attemptFocus(region, generation: focusGeneration, attempt: 0)
    }
    /// Something else takes the focus now: a region still waiting for its view doesn't.
    func cancelFocus() { focusGeneration += 1 }
    /// Focuses the region only if the current first responder went away (for
    /// example the previous page's web view after navigating).
    func focusIfLost(_ region: FocusRegion) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let responder = window.firstResponder
            if responder == nil || responder === window || (responder as? NSView)?.window !== window { self.focus(region) }
        }
    }
    private func attemptFocus(_ region: FocusRegion, generation: Int, attempt: Int) {
        guard generation == focusGeneration, let window else { return }
        let patient = attempt < 16
        if let target = focusTarget(region, patient: patient) {
            if window.firstResponder !== target { window.makeFirstResponder(target) }
            refreshRegion()
            // Navigating replaces the page a moment later, so a view found in the
            // same turn can belong to the outgoing page. If focus is lost with it,
            // find the new page's view.
            for delay in [0.12, 0.35, 0.8] where attempt < 30 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak target] in
                    guard let self, generation == self.focusGeneration, let window = self.window else { return }
                    let responder = window.firstResponder
                    let lost = target == nil || target?.window !== window || responder == nil || responder === window || (responder as? NSView)?.window !== window
                    if lost && (responder === window || responder == nil || responder === target) { self.attemptFocus(region, generation: generation, attempt: attempt + 1) }
                }
            }
            return
        }
        guard attempt < 30 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.attemptFocus(region, generation: generation, attempt: attempt + 1) }
    }

    private func focusTarget(_ region: FocusRegion, patient: Bool) -> NSView? {
        guard let window, let root = window.contentView else { return nil }
        let anchor = anchorViews(region).first
        func inside(_ rect: NSRect?) -> (NSView) -> Bool {
            { view in
                guard let rect, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
                let r = view.convert(view.visibleRect.isEmpty ? view.bounds : view.visibleRect, to: nil)
                return r.width > 1 && r.height > 1 && rect.contains(NSPoint(x: r.midX, y: r.midY))
            }
        }
        let rect = anchor.map { $0.convert($0.bounds, to: nil) }
        switch region {
        case .sidebar:
            return Self.descendants(root).first { $0 is NSOutlineView && inside(rect)($0) }
                ?? Self.descendants(root).first { $0 is NSTableView && inside(rect)($0) } ?? (patient ? nil : anchor)
        case .discussion:
            let reply = anchorRect(.reply)
            // A discussion's spare view (#270) is hidden or transparent.
            let webs = Self.descendants(root).filter { $0 is WKWebView && !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 && inside(rect)($0) && !inside(reply)($0) }
            if let web = webs.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) { return web }
            if let list = Self.descendants(root).first(where: { $0 is NSTableView && inside(rect)($0) }) { return list }
            // A goal's discussion waits for its web view; other pages focus the page itself.
            return patient && anchor?.prefersContent != false ? nil : anchor
        case .canvas:
            return Self.descendants(root).first { String(describing: type(of: $0)).contains("InputView") && inside(rect)($0) } ?? (patient ? nil : anchor)
        case .artifacts:
            return anchor
        case .review:
            return Self.descendants(root).filter { $0 is WKWebView && inside(rect)($0) }.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height } ?? (patient ? nil : anchor)
        case .agent:
            // The mounted panel may be remote or show a manager unrelated
            // to the local selection. Prefer its actual terminal or editor.
            if let agentTerminal { return agentTerminal }
            if let editor = Self.descendants(root).first(where: {
                ($0 is FeedComposerTextView || $0 is AttachmentTextView) && inside(rect)($0)
            }) { return editor }
            if let id = model?.ui.selectedID, let placeholder = ResumeKeyView.KeyView.shown(id, in: window) { return placeholder }
            if patient, let id = model?.ui.selectedID, terminals?.isAttached(id) == true || model?.ui.selected?.canAttachTerminal == true { return nil }
            return Self.descendants(root).first { ($0 as? NSTextView)?.isEditable == true && inside(rect)($0) } ?? (patient ? nil : anchor)
        case .reply:
            return Self.descendants(root).first { $0 is AttachmentTextView && inside(rect)($0) }
                ?? (patient ? nil : Self.descendants(root).first { ($0 as? NSTextView)?.isEditable == true && inside(anchorRect(.discussion))($0) })
        }
    }

    /// Focuses a live agent question's first option once its view appears, or
    /// the agent's terminal if it doesn't.
    func focusAttention(_ id: String) {
        focusGeneration += 1
        pendingAttention = id
        NotificationCenter.default.post(name: .focusAttention, object: id)
        let generation = focusGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, generation == self.focusGeneration, self.pendingAttention == id else { return }
            self.pendingAttention = nil; self.focus(.agent)
        }
    }

    /// Esc in the reply box: back to where you were; the draft stays.
    func leaveReply() {
        let target = previousRegion.flatMap { $0 == .reply ? nil : $0 } ?? .discussion
        focus(target)
    }

    func visited(_ place: NavigationPlace) {
        var place = place
        if history.isInInbox { place.inboxItem = currentInboxItem?() }
        history.visit(place)
        if let id = Self.targetID(place.destination) { recents.visit(id) }
    }
    /// The quick switcher ID of a destination (see `NavigationTarget.id`).
    static func targetID(_ destination: Destination?) -> String? {
        switch destination {
        case .goal(let id): return "goal:" + id
        case .project(let id): return "project:" + id
        case .overview: return "page:" + NavigationTarget.overviewPage
        case .manager, .managerConversation: return "page:" + NavigationTarget.managerPage
        case .quickChat: return "page:" + NavigationTarget.quickChatPage
        case .chat(_, let id): return id.map { "session:" + $0 }
        case .scheduledGoals: return "page:" + NavigationTarget.scheduledGoalsPage
        case .newGoal, .review, nil: return nil
        }
    }

    static func descendants(_ view: NSView) -> [NSView] {
        var result: [NSView] = []
        var stack = [view]
        while let next = stack.popLast() { result.append(next); stack.append(contentsOf: next.subviews.reversed()) }
        return result
    }
}

final class Weak<T: AnyObject> { weak var value: T?; init(_ value: T) { self.value = value } }

private struct WorkspaceKeyboardKey: EnvironmentKey { static let defaultValue: WorkspaceKeyboard? = nil }
extension EnvironmentValues {
    var workspaceKeyboard: WorkspaceKeyboard? {
        get { self[WorkspaceKeyboardKey.self] }
        set { self[WorkspaceKeyboardKey.self] = newValue }
    }
}

/// An invisible view marking a region's extent. It can take focus itself when the
/// region has nothing focusable (for example a page with no list), so the
/// outline still shows where keys go.
final class RegionAnchorView: NSView {
    var region: FocusRegion = .discussion
    /// Whether focusing should wait for real content (a web view or list) first.
    var prefersContent = true
    var sendDictation: ((String) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func keyDown(with event: NSEvent) {}
}

private struct RegionAnchor: NSViewRepresentable {
    let region: FocusRegion
    let prefersContent: Bool
    let sendDictation: ((String) -> Void)?
    let keyboard: WorkspaceKeyboard?
    func makeNSView(context: Context) -> RegionAnchorView {
        let view = RegionAnchorView()
        updateNSView(view, context: context)
        return view
    }
    func updateNSView(_ view: RegionAnchorView, context: Context) {
        view.region = region; view.prefersContent = prefersContent; view.sendDictation = sendDictation
        keyboard?.register(view)
    }
}

/// A Mac-local preference shared by all workspace windows, including remote pages.
struct PaneHighlight: DynamicProperty {
    enum Mode: String, CaseIterable { case headerTint, outline, off }

    private static let key = "focusedPaneStyle"
    private static let legacyKey = "highlightFocusedPane"
    @AppStorage private var storedMode: Mode
    private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        if store.object(forKey: Self.key) == nil && store.bool(forKey: Self.legacyKey) {
            store.set(Mode.outline.rawValue, forKey: Self.key)
        }
        _storedMode = AppStorage(wrappedValue: .headerTint, Self.key, store: store)
    }

    var mode: Mode {
        get { storedMode }
        nonmutating set {
            storedMode = newValue
            store.set(newValue == .outline, forKey: Self.legacyKey)
        }
    }

    func showsOutline(focused: Bool) -> Bool { mode == .outline && focused }
    func tints(_ pane: WorkspacePane, focus: WorkspaceFocus?) -> Bool { mode == .headerTint && focus?.pane == pane }

    func chatBorder(focused: Bool, theme: WorkspaceTheme) -> (color: Color, width: CGFloat) {
        if showsOutline(focused: focused) { return (theme.focusColor.opacity(0.85), 2) }
        return (focused ? theme.secondaryTextColor : theme.borderColor, 1)
    }
}

/// Draw behind the inspector's status row or in the top safe area of a split-view column.
/// The window toolbar is shared, so changing its background would tint other columns too.
struct PaneHeaderTint: View {
    @ObservedObject var state: FocusRegionState
    let pane: WorkspacePane
    let increasedContrast: Bool
    var highlight = PaneHighlight()
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        if highlight.tints(pane, focus: state.focus) {
            let base: String = pane == .sidebar ? theme.color(.sidebar) : theme.background
            let tint = theme.focusedHeaderBackground(from: base, increasedContrast: increasedContrast)
            GeometryReader { geometry in
                let inset = geometry.safeAreaInsets.top
                Color(nsColor: NSColor(themeHex: tint))
                    .frame(height: pane == .agent ? geometry.size.height : inset)
                    .overlay(alignment: .bottom) {
                        if increasedContrast { theme.mutedTextColor.frame(height: 1) }
                    }
                    .offset(y: pane == .agent ? 0 : -inset)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Reply boxes draw their own focus outline over the usual text area border.
struct ReplyBoxBorder: View {
    let focused: Bool
    var highlight = PaneHighlight()
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let show = highlight.showsOutline(focused: focused)
        RoundedRectangle(cornerRadius: 8)
            .strokeBorder(show ? theme.focusColor.opacity(0.85) : theme.borderColor, lineWidth: show ? 2 : 1)
    }
}

/// The thin outline drawn on the focused region, in the theme's focus color.
private struct RegionOutline: View {
    @ObservedObject var state: FocusRegionState
    var highlight = PaneHighlight()
    let region: FocusRegion
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        if highlight.showsOutline(focused: state.region == region) {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(theme.focusColor.opacity(0.85), lineWidth: 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct KeyboardRegionModifier: ViewModifier {
    let region: FocusRegion
    let outline: Bool
    let prefersContent: Bool
    let sendDictation: ((String) -> Void)?
    @Environment(\.workspaceKeyboard) private var keyboard
    func body(content: Content) -> some View {
        content
            .background(RegionAnchor(region: region, prefersContent: prefersContent, sendDictation: sendDictation, keyboard: keyboard))
            .overlay { if outline, let keyboard { RegionOutline(state: keyboard.state, region: region) } }
    }
}

extension View {
    /// Marks this view as a focus region for ⌘1–⌘5/⌘R and optionally outlines it when focused.
    func keyboardRegion(_ region: FocusRegion, outline: Bool = true, prefersContent: Bool = true, sendDictation: ((String) -> Void)? = nil) -> some View {
        modifier(KeyboardRegionModifier(region: region, outline: outline, prefersContent: prefersContent, sendDictation: sendDictation))
    }
}

extension Notification.Name {
    /// Object: the key workspace's keyboard. Only its mounted feed listens.
    static let agentFind = Notification.Name("ymuxAgentFind")
    /// Object: goal ID. The goal's composer reloads its draft (with its reply
    /// target) and takes focus, as the Reply button does.
    static let composerReply = Notification.Name("ymuxComposerReply")
    /// Object: goal ID. The composer reloads its draft without taking focus.
    static let composerReload = Notification.Name("ymuxComposerReload")
    /// Object: attention ID. Its view focuses its first option.
    static let focusAttention = Notification.Name("ymuxFocusAttention")
    /// Object: `CanvasZoom`. The visible canvas zooms.
    static let canvasZoom = Notification.Name("ymuxCanvasZoom")
    /// Go → New Goal Options (⌃Tab): the composer moves focus between its text and its option chips.
    static let newGoalOptions = Notification.Name("ymuxNewGoalOptions")
    /// Object: `DictationDelivery`. The composer whose editor it names takes the text and sends.
    static let composerDictation = Notification.Name("ymuxComposerDictation")
}

/// Work for the focused editor (#428): insert `text` with auto-send off, or send
/// its draft after a normal paste when `text` is nil.
struct DictationDelivery {
    weak var editor: AttachmentTextView?
    let text: String?
    func post() { NotificationCenter.default.post(name: .composerDictation, object: self) }
}

enum CanvasZoom { case zoomIn, zoomOut, fit }
