import AppKit
import WebKit
import YmuxCore
import YmuxMac
import YmuxProtocol
import YmuxInlineApps

/// What a discussion page gives its inline apps (#356): where they're kept (the local
/// coordinator or a remote host), the page's apps, its look, and how a confirmed message goes
/// out (a reply in the goal's discussion, a message to the goal manager or quick chat) or into
/// the reply box.
@MainActor struct InlineAppPage {
    var host: InlineAppHost?
    /// The remote host's name, for messages; nil on this Mac.
    var hostName: String?
    var apps: [String: (ref: InlineApp.Ref, block: InlineApp.Block)]
    var theme: InlineAppTheme
    /// Posts an app's confirmed message; the block is the sending app's.
    var send: (String, InlineApp.Block) async throws -> Void
    var compose: (String) -> Void
    /// The open request an app's Send answers (#484), for the confirmation.
    var request: (InlineApp.Block) -> String? = { _ in nil }
}

/// Apps running at once, on this Mac (`InlineApp.maximumRunning`). An app starts by itself
/// when a slot is free; Run on another stops the one used longest ago, preferring one that's
/// scrolled out of view.
@MainActor final class InlineAppRuntime {
    static let shared = InlineAppRuntime()
    private var running: [ObjectIdentifier: WeakController] = [:]
    private struct WeakController { weak var controller: InlineAppController? }
    var count: Int { running.values.filter { $0.controller?.isRunning == true }.count }
    var hasRoom: Bool { count < InlineApp.maximumRunning }
    func started(_ controller: InlineAppController) { running[ObjectIdentifier(controller)] = WeakController(controller: controller) }
    func stopped(_ controller: InlineAppController) { running.removeValue(forKey: ObjectIdentifier(controller)) }
    /// Frees a slot for `controller`, stopping the least recently used other app.
    func makeRoom(for controller: InlineAppController) {
        let others = running.values.compactMap(\.controller).filter { $0 !== controller && $0.isRunning }
        guard others.count >= InlineApp.maximumRunning else { return }
        let victim = others.sorted { ($0.visible ? 1 : 0, $0.lastUsed) < ($1.visible ? 1 : 0, $1.lastUsed) }.first
        victim?.stop(reason: "Stopped to run another app")
    }
}

/// One app on a page: it loads the snapshot and state from the host, runs the sandbox
/// (`InlineAppWebView`), saves state as the app changes it, and asks before sending or opening.
@MainActor final class InlineAppController: NSObject, InlineAppDelegate {
    enum Status: Equatable { case stopped(String?), loading, running, failed(String), unsupported(String) }
    let ref: InlineApp.Ref
    let block: InlineApp.Block
    let snapshot: String
    var page: InlineAppPage
    private(set) var status: Status = .stopped(nil) { didSet { onChange?() } }
    private(set) var app: InlineAppWebView?
    var onChange: (() -> Void)?
    var visible = false
    private(set) var lastUsed = Date()
    var isRunning: Bool { status == .running || status == .loading }
    private var pendingState: String?? = nil
    private var saveTask: Task<Void, Never>?
    private var dialogOpen = false
    private var generation = 0

    init(ref: InlineApp.Ref, block: InlineApp.Block, snapshot: String, page: InlineAppPage) {
        self.ref = ref; self.block = block; self.snapshot = snapshot; self.page = page
        super.init()
        if let host = page.host, !host.supportsInlineApps { status = .unsupported("Update ymuxd on \(page.hostName ?? "the host") to use this app") }
        else if page.host == nil { status = .unsupported("This discussion can't run apps") }
    }

    func run() {
        guard !isRunning, let host = page.host, host.supportsInlineApps else { return }
        InlineAppRuntime.shared.makeRoom(for: self)
        InlineAppRuntime.shared.started(self)
        lastUsed = Date(); generation += 1
        let generation = generation
        status = .loading
        Task { @MainActor in
            do {
                async let html = host.inlineAppSnapshot(ref, snapshot: snapshot)
                async let state = host.inlineAppState(ref)
                let (page, saved) = try await (html, state)
                guard self.generation == generation, self.status == .loading else { return }
                let app = try await InlineAppWebView.make(html: page, state: saved, title: block.displayTitle, theme: self.page.theme, delegate: self)
                guard self.generation == generation, self.status == .loading else { app.stop(); return }
                self.app = app
                self.status = .running
            } catch {
                guard self.generation == generation else { return }
                InlineAppRuntime.shared.stopped(self)
                self.status = .failed(error.localizedDescription)
            }
        }
    }

    func stop(reason: String? = nil) {
        guard isRunning || app != nil else { return }
        generation += 1
        flushState()
        app?.stop(); app = nil
        InlineAppRuntime.shared.stopped(self)
        status = .stopped(reason)
    }

    /// Reload app source: the host copies the file again, and the page shows the new snapshot
    /// (a new controller). Asks first: the app's state starts over.
    func reload(in window: NSWindow?) {
        guard let host = page.host, host.supportsInlineApps else { return }
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = "Reload “\(block.displayTitle)” from its file?"
            alert.informativeText = "ymux reads \(block.path) again\(page.hostName.map { " on \($0)" } ?? ""). The app starts over: its saved choices are cleared."
            alert.addButton(withTitle: "Reload"); alert.addButton(withTitle: "Cancel")
            guard await Self.present(alert, in: window) == .alertFirstButtonReturn else { return }
            do { try await host.reloadInlineApp(ref); stop(reason: nil) }
            catch {
                let failure = NSAlert(); failure.messageText = "Couldn't reload the app"; failure.informativeText = error.localizedDescription
                _ = await Self.present(failure, in: window)
            }
        }
    }

    func setTheme(_ theme: InlineAppTheme) {
        guard theme != page.theme else { return }
        page.theme = theme
        app?.setTheme(theme)
    }

    // MARK: InlineAppDelegate

    func inlineAppSaveState(_ state: String?) {
        lastUsed = Date()
        pendingState = .some(state)
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.flushState()
        }
    }
    private func flushState() {
        saveTask?.cancel(); saveTask = nil
        guard let pending = pendingState, let host = page.host else { return }
        pendingState = nil
        let ref = ref, snapshot = snapshot
        Task { @MainActor in
            do { try await host.setInlineAppState(ref, snapshot: snapshot, state: pending) }
            catch { NSLog("ymux inline app: saving state failed: \(error.localizedDescription)") }
        }
    }

    func inlineAppSend(text: String, dataJSON: String?, title: String?) async -> String {
        lastUsed = Date()
        guard !dialogOpen else { return "cancelled" }
        dialogOpen = true; defer { dialogOpen = false }
        // Where this app's message goes, fixed now: the page may change while the sheet is up.
        let send = page.send, compose = page.compose
        let window = app?.webView.window
        let message: String
        do { message = try InlineApp.resultMessage(text: text, dataJSON: dataJSON) }
        catch {
            let failure = NSAlert(); failure.messageText = "“\(block.displayTitle)” can't send this"; failure.informativeText = error.localizedDescription
            _ = await Self.present(failure, in: window)
            return "cancelled"
        }
        let alert = NSAlert()
        // The block's title, not one the app passes: the app can't word ymux's question.
        alert.messageText = "Send this from “\(block.displayTitle)”?"
        if let request = page.request(block) {
            alert.informativeText = "It's posted in the goal's discussion as your reply to “\(request.count > 200 ? String(request.prefix(200)) + "…" : request)”, as if you had typed it, and that request leaves your list."
        } else {
            alert.informativeText = "It's posted as your reply" + (ref.surface == .manager ? " to the goal manager" : ref.surface == .quickChat ? " to quick chat" : " in the goal's discussion") + ", as if you had typed it."
        }
        alert.accessoryView = Self.preview(text: text, dataJSON: dataJSON)
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Put in Reply Box")
        alert.addButton(withTitle: "Cancel")
        // NSAlert scrolls the box while it lays out the sheet; start it at the top once shown.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard let box = alert.accessoryView as? NSScrollView else { return }
            box.contentView.scroll(to: .zero); box.reflectScrolledClipView(box.contentView)
        }
        switch await Self.present(alert, in: window) {
        case .alertFirstButtonReturn:
            do { try await send(message, block); return "sent" }
            catch {
                let failure = NSAlert(); failure.messageText = "Couldn't send"; failure.informativeText = error.localizedDescription
                _ = await Self.present(failure, in: window)
                return "cancelled"
            }
        case .alertSecondButtonReturn:
            compose(message)
            return "composer"
        default: return "cancelled"
        }
    }

    func inlineAppOpenLink(_ url: URL) async -> Bool {
        guard !dialogOpen else { return false }
        dialogOpen = true; defer { dialogOpen = false }
        let alert = NSAlert()
        alert.messageText = "Open this link from “\(block.displayTitle)”?"
        alert.informativeText = String(url.absoluteString.prefix(600))
        alert.addButton(withTitle: "Open"); alert.addButton(withTitle: "Cancel")
        guard await Self.present(alert, in: app?.webView.window) == .alertFirstButtonReturn else { return false }
        return NSWorkspace.shared.open(url)
    }

    func inlineAppStopped(_ reason: String) {
        app?.stop(); app = nil
        InlineAppRuntime.shared.stopped(self)
        status = .failed(reason)
    }

    // MARK: Dialogs

    #if DEBUG || YMUX_PROBE
    /// For a capture in a window kept behind (#484): answers a question without showing it.
    static var captureAnswer: ((NSAlert) -> NSApplication.ModalResponse)?
    #endif
    static func present(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        #if DEBUG || YMUX_PROBE
        if let answer = captureAnswer { return answer(alert) }
        #endif
        guard !WindowPresentation.staysBehind else { return .cancel }
        guard let window else { return alert.runModal() }
        return await withCheckedContinuation { continuation in alert.beginSheetModal(for: window) { continuation.resume(returning: $0) } }
    }
    /// The message and its data, as the reply will carry them, in a small scrolling box.
    static func preview(text: String, dataJSON: String?) -> NSView {
        var shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dataJSON, !dataJSON.isEmpty, dataJSON != "null" {
            let value = try? JSONSerialization.jsonObject(with: Data(dataJSON.utf8), options: .fragmentsAllowed)
            let summary: String
            switch value {
            case let object as [String: Any]: summary = "\(object.count) \(object.count == 1 ? "field" : "fields")"
            case let array as [Any]: summary = "\(array.count) \(array.count == 1 ? "item" : "items")"
            default: summary = "a value"
            }
            let pretty = (value.flatMap { JSONSerialization.isValidJSONObject($0) ? try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) : nil })
                .map { String(decoding: $0, as: UTF8.self) } ?? dataJSON
            shown += (shown.isEmpty ? "" : "\n\n") + "Data (\(summary), \(ByteCountFormatter.string(fromByteCount: Int64(dataJSON.utf8.count), countStyle: .file))):\n" + pretty
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        // A text view that grows with its text and scrolls in the box, from the top.
        textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true; textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        textView.isEditable = false; textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = shown
        textView.autoresizingMask = [.width]
        textView.setAccessibilityIdentifier("inlineAppSendPreview")
        scroll.documentView = textView
        // The text starts at its beginning: the selection would otherwise be at its end, in view.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        return scroll
    }
}

/// The views over a discussion's app slots. The page (JavaScript off) reports where its slots
/// are (`InlineAppMarkup.slotScript`); each slot gets a `InlineAppSlotView` at that place,
/// clipped to the discussion, with the app's sandboxed view inside. Clicks outside the slots go
/// through to the page.
@MainActor final class InlineAppOverlay: NSView {
    static let world = WKContentWorld.world(name: "ymux-ledger-apps")
    struct Slot: Equatable { let key: String, snapshot: String; let frame: NSRect }
    var page: InlineAppPage? {
        didSet {
            guard let page else { clear(); return }
            for slot in slots.values { slot.controller.page.host = page.host; slot.controller.page.send = page.send; slot.controller.page.compose = page.compose; slot.controller.page.request = page.request; slot.controller.setTheme(page.theme) }
        }
    }
    private var slots: [String: InlineAppSlotView] = [:]
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.masksToBounds = true; clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    /// Stops every app and removes the views: the page went away.
    func clear() {
        for slot in slots.values { slot.controller.stop(); slot.removeFromSuperview() }
        slots = [:]
    }

    /// The page's report: where each slot is now.
    func update(_ reported: [Slot], viewport: NSSize) {
        guard let page else { clear(); return }
        var seen = Set<String>()
        for slot in reported {
            guard let app = page.apps[slot.key], app.block.snapshot == slot.snapshot else { continue }
            let id = slot.key + "|" + slot.snapshot
            seen.insert(id)
            let view: InlineAppSlotView
            if let existing = slots[id] { view = existing }
            else {
                view = InlineAppSlotView(controller: InlineAppController(ref: app.ref, block: app.block, snapshot: slot.snapshot, page: page))
                slots[id] = view
                addSubview(view)
            }
            if view.frame != slot.frame { view.frame = slot.frame }
            let onScreen = slot.frame.maxY > 0 && slot.frame.minY < viewport.height
            view.controller.visible = onScreen
            // A new app starts by itself when it's in view and there's room.
            if onScreen, case .stopped(nil) = view.controller.status, !view.startedOnce, InlineAppRuntime.shared.hasRoom {
                view.startedOnce = true
                view.controller.run()
            }
        }
        for (id, view) in slots where !seen.contains(id) {
            view.controller.stop(); view.removeFromSuperview(); slots[id] = nil
        }
    }
}

/// One slot: a header with the app's title and its Run/Stop and Reload controls, and the app.
@MainActor final class InlineAppSlotView: NSView {
    let controller: InlineAppController
    var startedOnce = false
    private let header = NSView()
    private let title = NSTextField(labelWithString: "")
    private let note = NSTextField(labelWithString: "")
    private let runButton = NSButton(title: "Run", target: nil, action: nil)
    private let reloadButton = NSButton(title: "", target: nil, action: nil)
    private let content = NSView()
    private let message = NSTextField(wrappingLabelWithString: "")
    override var isFlipped: Bool { true }

    init(controller: InlineAppController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8; layer?.masksToBounds = true; layer?.borderWidth = 1
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel("App: " + controller.block.displayTitle)
        setAccessibilityIdentifier("inlineApp")
        title.stringValue = controller.block.displayTitle
        title.font = .systemFont(ofSize: 12.5, weight: .semibold); title.lineBreakMode = .byTruncatingTail
        note.font = .systemFont(ofSize: 11.5); note.lineBreakMode = .byTruncatingTail
        for button in [runButton, reloadButton] { button.bezelStyle = .accessoryBarAction; button.controlSize = .small; button.target = self }
        runButton.action = #selector(toggle); runButton.setAccessibilityIdentifier("inlineAppRun")
        reloadButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload app source")
        reloadButton.toolTip = "Reload app source: read \(controller.block.path) again"
        reloadButton.action = #selector(reload); reloadButton.setAccessibilityIdentifier("inlineAppReload")
        message.alignment = .center; message.font = .systemFont(ofSize: 12)
        for view in [title, note, runButton, reloadButton] { header.addSubview(view) }
        addSubview(header); addSubview(content); content.addSubview(message)
        controller.onChange = { [weak self] in self?.refresh() }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var colors: InlineAppTheme { controller.page.theme }
    override func layout() {
        super.layout()
        let height = CGFloat(InlineAppMarkup.headerHeight)
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
        content.frame = NSRect(x: 0, y: height, width: bounds.width, height: max(0, bounds.height - height))
        let buttons = [reloadButton, runButton]
        var x = bounds.width - 8
        for button in buttons where !button.isHidden {
            button.sizeToFit()
            x -= button.frame.width
            button.frame.origin = NSPoint(x: x, y: (height - button.frame.height) / 2)
            x -= 6
        }
        title.sizeToFit()
        let titleWidth = min(title.frame.width, max(40, x - 12 - 60))
        title.frame = NSRect(x: 12, y: (height - title.frame.height) / 2, width: titleWidth, height: title.frame.height)
        note.sizeToFit()
        note.frame = NSRect(x: title.frame.maxX + 8, y: (height - note.frame.height) / 2, width: max(0, x - title.frame.maxX - 12), height: note.frame.height)
        controller.app?.webView.frame = content.bounds
        message.frame = content.bounds.insetBy(dx: 24, dy: max(0, content.bounds.height / 2 - 30))
    }

    private func refresh() {
        layer?.backgroundColor = NSColor(themeHex: String(colors.background.dropFirst())).cgColor
        layer?.borderColor = NSColor(themeHex: String(colors.border.dropFirst())).cgColor
        header.wantsLayer = true
        header.layer?.backgroundColor = NSColor(themeHex: String(colors.border.dropFirst())).withAlphaComponent(0.35).cgColor
        title.textColor = NSColor(themeHex: String(colors.text.dropFirst()))
        note.textColor = NSColor(themeHex: String(colors.secondaryText.dropFirst()))
        message.textColor = note.textColor
        let supported: Bool
        switch controller.status {
        case .running: note.stringValue = ""; runButton.title = "Stop"; message.stringValue = ""; supported = true
        case .loading: note.stringValue = "Loading…"; runButton.title = "Stop"; message.stringValue = ""; supported = true
        case .stopped(let reason):
            note.stringValue = reason ?? ""; runButton.title = "Run"; supported = true
            message.stringValue = InlineAppRuntime.shared.hasRoom ? "Stopped. Run starts it again with its saved choices." : "\(InlineApp.maximumRunning) apps are running. Run stops the one used longest ago."
        case .failed(let reason): note.stringValue = ""; runButton.title = "Run"; message.stringValue = reason; supported = true
        case .unsupported(let reason): note.stringValue = ""; message.stringValue = reason; supported = false
        }
        runButton.isHidden = !supported
        reloadButton.isHidden = !supported
        if let web = controller.app?.webView {
            if web.superview !== content { content.addSubview(web, positioned: .below, relativeTo: message) }
            message.isHidden = true
        } else { message.isHidden = false }
        needsLayout = true
    }

    @objc private func toggle() {
        if controller.isRunning { controller.stop(reason: nil) } else { controller.run() }
    }
    @objc private func reload() { controller.reload(in: window) }
}
