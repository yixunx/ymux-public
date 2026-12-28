import AppKit
import SwiftUI
import GhosttyKit
import YmuxCore
import YmuxMac
import YmuxCanvas

/// The text/plain entry of Ghostty clipboard contents (binary-safe, not NUL-terminated).
private func plainText(_ contents: UnsafePointer<ghostty_clipboard_content_s>?, _ count: Int) -> String? {
    guard let contents else { return nil }
    for entry in UnsafeBufferPointer(start: contents, count: count) where entry.mime.map({ String(cString: $0) }) == "text/plain" {
        guard let data = entry.data, entry.len > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: data, count: entry.len), as: UTF8.self)
    }
    return nil
}

/// Answers a Ghostty clipboard read with at most one text/plain entry.
private func completeClipboardRequest(_ surface: ghostty_surface_t, text: String?, available: [String], state: UnsafeMutableRawPointer?, confirmed: Bool = false) {
    let mime = strdup("text/plain"), names = available.map { strdup($0) }
    defer { free(mime); names.forEach { free($0) } }
    var bytes = Array((text ?? "").utf8CString.dropLast())
    bytes.withUnsafeMutableBufferPointer { buffer in
        let entries = text == nil ? [] : [ghostty_clipboard_content_s(mime: mime, data: buffer.baseAddress, len: buffer.count)]
        let pointers = names.map { UnsafePointer($0) }
        entries.withUnsafeBufferPointer { contents in
            pointers.withUnsafeBufferPointer { availableBuffer in
                var complete = ghostty_clipboard_complete_s(contents: contents.baseAddress, contents_len: contents.count, available: availableBuffer.baseAddress, available_len: availableBuffer.count, confirmed: confirmed, remember: false)
                ghostty_surface_complete_clipboard_request(surface, &complete, state)
            }
        }
    }
}

// A process-wide Ghostty runtime. Each view is a separate PTY + Codex TUI client.
// The Codex conversation continues to belong to the shared app-server.
final class TerminalRuntime {
    static let shared = TerminalRuntime()
    private(set) var app: ghostty_app_t?
    private var config: ghostty_config_t?
    private let tickLock = NSLock()
    private var scheduled = false
    private(set) var error: String?

    private init() {
        guard ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS,
              let config = ghostty_config_new() else { error = "Ghostty initialization failed"; return }
        self.config = config
        do { try Self.loadConfiguration(config, theme: .classic, fontSize: 14) }
        catch { self.error = "Cannot configure Ghostty: \(error.localizedDescription)"; return }
        var runtime = ghostty_runtime_config_s()
        runtime.userdata = Unmanaged.passUnretained(self).toOpaque()
        runtime.supports_selection_clipboard = false
        runtime.wakeup_cb = { raw in
            guard let raw else { return }
            Unmanaged<TerminalRuntime>.fromOpaque(raw).takeUnretainedValue().scheduleTick()
        }
        runtime.action_cb = { _, target, action in
            guard target.tag == GHOSTTY_TARGET_SURFACE, let surface = target.target.surface,
                  let raw = ghostty_surface_userdata(surface) else { return false }
            let view = Unmanaged<EmbeddedTerminalView>.fromOpaque(raw).takeUnretainedValue()
            if action.tag == GHOSTTY_ACTION_SHOW_CHILD_EXITED {
                let status = action.action.child_exited.exit_code
                DispatchQueue.main.async { [weak view] in view?.childExited(status: status) }; return true
            }
            if action.tag == GHOSTTY_ACTION_OPEN_URL {
                let link = action.action.open_url
                guard let bytes = link.url,
                      let text = String(bytes: UnsafeRawBufferPointer(start: bytes, count: Int(link.len)), encoding: .utf8),
                      let url = URL(string: text), url.scheme != nil else { return false }
                // Ghostty owns the callback buffer. Copy it before returning, and
                // let macOS open the explicit user-clicked link in its default app
                // (ymux opens its own goal, review and trigger links).
                DispatchQueue.main.async { if !ReviewLinks.open(url), !NSWorkspace.shared.open(url) { NSSound.beep() } }
                return true
            }
            if action.tag == GHOSTTY_ACTION_MOUSE_OVER_LINK {
                let link = action.action.mouse_over_link
                let text = link.url.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: Int(link.len)), as: UTF8.self) } ?? ""
                DispatchQueue.main.async { [weak view] in view?.hoveredLink = text.isEmpty ? nil : text }
                return true
            }
            if action.tag == GHOSTTY_ACTION_START_SEARCH {
                let needle = action.action.start_search.needle.map { String(cString: $0) }
                DispatchQueue.main.async { [weak view] in view?.showSearch(needle: needle) }; return true
            }
            if action.tag == GHOSTTY_ACTION_END_SEARCH {
                DispatchQueue.main.async { [weak view] in view?.hideSearch() }; return true
            }
            if action.tag == GHOSTTY_ACTION_SEARCH_TOTAL {
                let total = action.action.search_total.total
                DispatchQueue.main.async { [weak view] in view?.findBar.updateTotal(total) }; return true
            }
            if action.tag == GHOSTTY_ACTION_SEARCH_SELECTED {
                let selected = action.action.search_selected.selected
                DispatchQueue.main.async { [weak view] in view?.findBar.updateSelected(selected) }; return true
            }
            if action.tag == GHOSTTY_ACTION_RING_BELL { NSSound.beep(); return true }
            return false
        }
        // ymux serves and accepts plain text only; Ghostty asks by MIME type.
        runtime.read_clipboard_cb = { raw, _, state, mimes, count, list in
            guard let raw else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
            let view = Unmanaged<EmbeddedTerminalView>.fromOpaque(raw).takeUnretainedValue()
            guard let surface = view.surface else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
            let text = NSPasteboard.general.string(forType: .string)
            let wantsText = (0..<count).contains { mimes?[$0].map { String(cString: $0) } == "text/plain" }
            let served = wantsText ? text : nil
            guard served != nil || list else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
            completeClipboardRequest(surface, text: served, available: list && text != nil ? ["text/plain"] : [], state: state)
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
        runtime.confirm_read_clipboard_cb = { raw, confirm, state, _ in
            guard let raw else { return }
            let view = Unmanaged<EmbeddedTerminalView>.fromOpaque(raw).takeUnretainedValue()
            guard let surface = view.surface else { return }
            guard let confirm, !WindowPresentation.staysBehind else { ghostty_surface_deny_clipboard_request(surface, state); return }
            let text = plainText(confirm.pointee.contents, confirm.pointee.contents_len)
            let available = (0..<confirm.pointee.available_len).compactMap { confirm.pointee.available?[$0].map { String(cString: $0) } }
            let alert = NSAlert(); alert.messageText = "Allow this terminal to read the clipboard?"
            alert.addButton(withTitle: "Allow"); alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { completeClipboardRequest(surface, text: text, available: available, state: state, confirmed: true) }
            else { ghostty_surface_deny_clipboard_request(surface, state) }
        }
        runtime.write_clipboard_cb = { _, _, content, count, confirm in
            guard let text = plainText(content, count) else { return }
            if confirm {
                guard !WindowPresentation.staysBehind else { return }
                let alert = NSAlert(); alert.messageText = "Allow this terminal to replace the clipboard?"
                alert.addButton(withTitle: "Allow"); alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        }
        runtime.close_surface_cb = { raw, _ in
            guard let raw else { return }
            let view = Unmanaged<EmbeddedTerminalView>.fromOpaque(raw).takeUnretainedValue()
            DispatchQueue.main.async { [weak view] in view?.childExited() }
        }
        app = ghostty_app_new(&runtime, config)
        if app == nil { error = "Ghostty could not create its rendering runtime" }
    }
    private(set) var theme = WorkspaceTheme.classic
    private var fontSize = 14.0
    private static func loadConfiguration(_ config: ghostty_config_t, theme: WorkspaceTheme, fontSize: Double) throws {
        // Isolate host-specific bindings from the user's standalone Ghostty config.
        let palette = (theme.terminalPalette ?? []).enumerated().map { "palette = \($0.offset)=#\($0.element)\n" }.joined()
        let settings = palette + """
        font-family = Menlo
        font-size = \(fontSize)
        background = \(theme.terminal)
        foreground = \(theme.foreground)
        shell-integration = none
        clipboard-read = ask
        clipboard-write = allow
        copy-on-select = clipboard
        mouse-shift-capture = false
        minimum-contrast = 3
        confirm-close-surface = false
        window-padding-x = 8
        window-padding-y = 8
        """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ghostty-\(UUID().uuidString).conf")
        defer { try? FileManager.default.removeItem(at: file) }
        try settings.write(to: file, atomically: true, encoding: .utf8)
        file.path.withCString { ghostty_config_load_file(config, $0) }
        ghostty_config_finalize(config)
    }
    func applyAppearance(_ settings: YmuxCore.Settings) {
        let theme = settings.workspaceTheme, fontSize = settings.terminalTextSize
        guard theme != self.theme || fontSize != self.fontSize, let app, let next = ghostty_config_new() else { return }
        do { try Self.loadConfiguration(next, theme: theme, fontSize: fontSize) }
        catch { ghostty_config_free(next); self.error = error.localizedDescription; return }
        ghostty_app_update_config(app, next)
        if let previous = config { ghostty_config_free(previous) }
        config = next; self.theme = theme; self.fontSize = fontSize
    }
    private func scheduleTick() {
        tickLock.lock(); let already = scheduled; scheduled = true; tickLock.unlock()
        guard !already else { return }
        DispatchQueue.main.async {
            self.tickLock.lock(); self.scheduled = false; self.tickLock.unlock()
            if let app = self.app { ghostty_app_tick(app) }
        }
    }
}

/// Frees closed Ghostty surfaces once that can't block (#481). Freeing a surface joins
/// its renderer thread, and the renderer waits for the GPU to finish its frames: with the
/// screen locked the GPU can stop for good, and a free on the main thread then hung the
/// whole app. So closing only begins the free (`ghostty_surface_begin_free`): the
/// terminal's process gets SIGHUP from its IO thread right away and no more callbacks
/// come. The surface is freed when its threads have exited and the GPU holds none of its
/// frames; one the GPU never finishes stays allocated, and the watchdog log names it.
@MainActor final class SurfaceReaper {
    static let shared = SurfaceReaper()
    private struct Closing { let surface: ghostty_surface_t; let since: Date; var reported = false }
    private var closing: [Closing] = []
    private var timer: Timer?
    /// Closed surfaces that aren't freed yet.
    var pending: Int { closing.count }
    /// Surfaces freed so far, for harnesses and the log.
    private(set) var freed = 0
    /// Told once about each surface still waiting after 30 s.
    var onSlow: ((String) -> Void)?

    func close(_ surface: ghostty_surface_t) {
        ghostty_surface_begin_free(surface)
        closing.append(Closing(surface: surface, since: Date()))
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in MainActor.assumeIsolated { SurfaceReaper.shared.poll() } }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    /// From a view's deinit, which can't call into the main actor directly.
    nonisolated static func closeFromDeinit(_ surface: ghostty_surface_t) {
        nonisolated(unsafe) let surface = surface
        if Thread.isMainThread { MainActor.assumeIsolated { shared.close(surface) } }
        else { DispatchQueue.main.async { MainActor.assumeIsolated { shared.close(surface) } } }
    }
    private func poll() {
        for i in closing.indices where !closing[i].reported && Date().timeIntervalSince(closing[i].since) > 30 {
            closing[i].reported = true
            onSlow?("a closed terminal is still waiting for its renderer or the GPU after 30 s; \(closing.count) closed terminals not freed yet")
        }
        closing.removeAll { item in
            guard ghostty_surface_free_ready(item.surface) else { return false }
            // The GPU's last frame may have queued its presentation on the main queue, with the
            // surface's layer: free after it.
            nonisolated(unsafe) let surface = item.surface
            DispatchQueue.main.async { ghostty_surface_free(surface); MainActor.assumeIsolated { SurfaceReaper.shared.freed += 1 } }
            return true
        }
        if closing.isEmpty { timer?.invalidate(); timer = nil }
    }
}

final class EmbeddedTerminalView: NSView, NSTextInputClient {
    private(set) var surface: ghostty_surface_t?
    /// The display last given to Ghostty: each call queues a renderer message, so it's sent on changes only (#481).
    private var displayID: UInt32?
    var canType: () -> Bool = { false }
    var onExit: ((UInt32?) -> Void)?
    /// The person sent the program a key, text or a click.
    var onInput: ((TerminalInputKind) -> Void)?
    /// The grid's columns and rows whenever they change; a remote terminal sends them to its host.
    var onGridSize: ((Int, Int) -> Void)?
    private var grid = (columns: 0, rows: 0)
    var gridSize: (columns: Int, rows: Int) { grid }
    private var marked = NSMutableAttributedString()
    private var textForKey: [String]?
    private var tracking: NSTrackingArea?
    private var selectingLocally = false
    let findBar = TerminalFindBar()
    private var windowObservers: [NSObjectProtocol] = []
    private var interactionHint: String { provider == .codex ? "Drag for Codex selection · ⌘C to copy · Shift-drag for terminal selection · ⌘F to find · ⌘-click to open links" : "\(provider.title) terminal · Shift-drag to select · ⌘C to copy · ⌘F to find" }
    var hoveredLink: String? {
        didSet {
            toolTip = hoveredLink
            (hoveredLink == nil ? NSCursor.iBeam : NSCursor.pointingHand).set()
        }
    }
    private(set) var ended = false
    /// Whether the theme was light when this terminal started: see `AgentProvider.colorsAreStale`.
    let startedOnLightTerminal = TerminalRuntime.shared.theme.isLightTerminal

    private let provider: AgentProvider
    /// `environment` is added to the terminal's process environment, in memory (#209).
    init(command: String, cwd: String, provider: AgentProvider = .codex, environment: [String: String] = [:]) throws {
        self.provider = provider
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 650))
        wantsLayer = true
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel(provider.title + " terminal"); setAccessibilityHelp(interactionHint)
        guard let app = TerminalRuntime.shared.app else { throw YmuxError.message(TerminalRuntime.shared.error ?? "Ghostty unavailable") }
        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque()))
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        config.font_size = 0; config.wait_after_command = true
        let keys = environment.keys.sorted().map { strdup($0) }, values = environment.keys.sorted().map { strdup(environment[$0]!) }
        defer { keys.forEach { free($0) }; values.forEach { free($0) } }
        var variables = zip(keys, values).map { ghostty_env_var_s(key: $0, value: $1) }
        cwd.withCString { directory in command.withCString { cmd in variables.withUnsafeMutableBufferPointer { vars in
            config.working_directory = directory; config.command = cmd
            config.env_vars = vars.baseAddress; config.env_var_count = vars.count
            surface = ghostty_surface_new(app, &config)
        } } }
        guard surface != nil else { throw YmuxError.message("Ghostty could not create a terminal surface") }
        findBar.isHidden = true
        findBar.onChange = { [weak self] query in self?.binding("search:" + query) }
        findBar.onNavigate = { [weak self] previous in self?.binding(previous ? "navigate_search:previous" : "navigate_search:next") }
        findBar.onClose = { [weak self] in self?.endTerminalSearch(nil) }
        resizeSurface()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    deinit { windowObservers.forEach { NotificationCenter.default.removeObserver($0) }; if let surface { SurfaceReaper.closeFromDeinit(surface) } }
    /// Ends the terminal's process and stops its callbacks at once; the surface is freed
    /// later, when that can't wait on its renderer (`SurfaceReaper`, #481).
    func close() {
        ended = true; onExit = nil
        if let surface { self.surface = nil; SurfaceReaper.shared.close(surface) }
    }
    /// At quit: stop reporting, but keep the surface. Process exit closes the
    /// pty, and the kernel hangs it up so the child gets SIGHUP (#208).
    func abandonForQuit() { ended = true; onExit = nil }
    func writeAgyInput(_ text: String) throws {
        guard !ended, let surface else { throw YmuxError.message("Antigravity's terminal is closed.") }
        // Ghostty text: sends literal bytes to this PTY, bypassing the clipboard,
        // keyboard focus, and the extra bracketed-paste wrapping in surface_text.
        let encoded = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\u{1b}", with: "\\x1b")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        let action = "text:" + encoded
        guard action.withCString({ ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }) else {
            throw YmuxError.message("Ghostty couldn't send the Antigravity input.")
        }
    }
    /// The active grid only for draft checks, otherwise the screen including scrollback.
    func screenText(active: Bool = false) -> String {
        guard let surface else { return "" }
        let start = ghostty_point_s(tag: active ? GHOSTTY_POINT_ACTIVE : GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0)
        let end = ghostty_point_s(tag: active ? GHOSTTY_POINT_ACTIVE : GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, ghostty_selection_s(top_left: start, bottom_right: end, rectangle: false), &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let bytes = text.text else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: bytes, count: Int(text.text_len)), as: UTF8.self)
    }
    func childExited(status: UInt32? = nil) {
        guard !ended else { return }; ended = true
        onExit?(status)
    }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func becomeFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, true) }; return true
    }
    override func resignFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, false) }; return true
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }; windowObservers = []
        if let window {
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.resizeSurface() })
            }
        }
        resizeSurface()
        if let surface { ghostty_surface_set_occlusion(surface, window != nil); if window == nil { ghostty_surface_set_focus(surface, false) } }
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resizeSurface() }
    override func layout() { super.layout(); resizeSurface() }
    private func resizeSurface() {
        // Detached pooled terminals retain their last display geometry until mounted.
        guard let surface, let window, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window.backingScaleFactor
        let pixels = convertToBacking(bounds).size
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        CATransaction.commit()
        ghostty_surface_set_content_scale(surface, pixels.width / bounds.width, pixels.height / bounds.height)
        ghostty_surface_set_size(surface, UInt32(max(1, pixels.width.rounded())), UInt32(max(1, pixels.height.rounded())))
        if let number = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, number.uint32Value != displayID {
            displayID = number.uint32Value; ghostty_surface_set_display_id(surface, number.uint32Value)
        }
        ghostty_surface_refresh(surface)
        let size = ghostty_surface_size(surface)
        if Int(size.columns) != grid.columns || Int(size.rows) != grid.rows, size.columns > 0, size.rows > 0 {
            grid = (Int(size.columns), Int(size.rows)); onGridSize?(grid.columns, grid.rows)
        }
    }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(next); tracking = next; super.updateTrackingAreas()
    }
    private func mods(_ event: NSEvent) -> ghostty_input_mods_e {
        var value: UInt32 = 0
        for (flag, bit) in [(NSEvent.ModifierFlags.shift, GHOSTTY_MODS_SHIFT), (.control, GHOSTTY_MODS_CTRL), (.option, GHOSTTY_MODS_ALT), (.command, GHOSTTY_MODS_SUPER), (.capsLock, GHOSTTY_MODS_CAPS)] {
            if event.modifierFlags.contains(flag) { value |= bit.rawValue }
        }
        return ghostty_input_mods_e(rawValue: value)
    }
    private func key(_ event: NSEvent, action: ghostty_input_action_e, text: String? = nil) {
        guard let surface, canType() else { return }
        if action != GHOSTTY_ACTION_RELEASE {
            let modified = !event.modifierFlags.intersection([.control, .option, .command]).isEmpty
            onInput?(!modified && text?.isEmpty == false ? .text : .key)
        }
        var input = ghostty_input_key_s(); input.action = action; input.keycode = UInt32(event.keyCode)
        input.mods = mods(event); input.composing = hasMarkedText()
        input.unshifted_codepoint = (event.characters(byApplyingModifiers: []) ?? "").unicodeScalars.first?.value ?? 0
        if let text, !text.isEmpty {
            input.consumed_mods = ghostty_input_mods_e(rawValue: input.mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue)
            text.withCString { input.text = $0; _ = ghostty_surface_key(surface, input) }
        } else { _ = ghostty_surface_key(surface, input) }
    }
    override func keyDown(with event: NSEvent) {
        guard canType() else { NSSound.beep(); return }
        if event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            key(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS); return
        }
        let wasMarked = hasMarkedText()
        textForKey = []; interpretKeyEvents([event]); let output = textForKey ?? []; textForKey = nil
        if !output.isEmpty { for text in output { key(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS, text: text) } }
        else if !wasMarked && !hasMarkedText() { key(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS) }
    }
    override func keyUp(with event: NSEvent) { key(event, action: GHOSTTY_ACTION_RELEASE) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self || findBar.hasSearchFocus else { return false }
        if event.keyCode == 53, !findBar.isHidden { endTerminalSearch(nil); return true }
        if window?.firstResponder === self, TerminalKeyRouting.claimsKeyEquivalent(event) { keyDown(with: event); return true }
        guard event.modifierFlags.contains(.command) else { return false }
        if event.charactersIgnoringModifiers?.lowercased() == "f" { findInTerminal(nil); return true }
        if event.charactersIgnoringModifiers?.lowercased() == "g", !findBar.isHidden, !event.modifierFlags.contains(.option) {
            if event.modifierFlags.contains(.shift) { findPreviousInTerminal(nil) } else { findNextInTerminal(nil) }
            return true
        }
        guard window?.firstResponder === self else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": copy(nil); return true
        case "v": paste(nil); return true
        case "a": selectAll(nil); return true
        default: return false
        }
    }
    @objc func findInTerminal(_ sender: Any?) { binding("start_search") }
    @objc func findNextInTerminal(_ sender: Any?) { binding("navigate_search:next") }
    @objc func findPreviousInTerminal(_ sender: Any?) { binding("navigate_search:previous") }
    @objc func endTerminalSearch(_ sender: Any?) {
        binding("end_search"); hideSearch()
        window?.makeFirstResponder(self)
    }
    func showSearch(needle: String?) {
        guard surface != nil else { return }
        let wasHidden = findBar.isHidden
        findBar.isHidden = false
        findBar.begin(needle: needle, restart: wasHidden)
    }
    func hideSearch() {
        guard !findBar.isHidden else { return }
        let restoreFocus = findBar.hasSearchFocus
        findBar.isHidden = true
        if restoreFocus { window?.makeFirstResponder(self) }
    }
    @objc func copy(_ sender: Any?) {
        guard let surface else { return }
        var selection = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &selection) else {
            if provider == .codex, canType(), ghostty_surface_mouse_captured(surface) {
                // Ordinary drags belong to Codex, not Ghostty. Ctrl-Insert is
                // Codex's copy-only key: unlike Ctrl-C it cannot interrupt/exit
                // when no selection exists. Send its CSI directly so terminal
                // clipboard keybindings cannot intercept it again.
                binding("text:\\x1b[2;5~")
            }
            return
        }
        defer { ghostty_surface_free_text(surface, &selection) }
        guard let text = selection.text else { return }
        let value = String(decoding: UnsafeRawBufferPointer(start: text, count: Int(selection.text_len)), as: UTF8.self)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    override func selectAll(_ sender: Any?) { binding("select_all") }
    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let menu = NSMenu(); menu.autoenablesItems = false
        for (title, action, enabled) in [
            ("Copy", #selector(copy(_:)), surface.map { ghostty_surface_has_selection($0) || (canType() && ghostty_surface_mouse_captured($0)) } ?? false),
            ("Paste", #selector(paste(_:)), canType() && (clipboardHasImage || NSPasteboard.general.string(forType: .string) != nil)),
            ("Select All", #selector(selectAll(_:)), surface != nil),
            ("Find…", #selector(findInTerminal(_:)), surface != nil)
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.isEnabled = enabled; menu.addItem(item)
        }
        return menu
    }
    private var clipboardHasImage: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil)
    }
    @objc func paste(_ sender: Any?) {
        guard canType(), let surface else { return }
        onInput?(clipboardHasImage ? .key : .text)
        if clipboardHasImage {
            // Codex reads the original clipboard image itself on Control-V,
            // including its attachment/error handling. Do not turn an image's
            // optional text representation into a plain-text paste instead.
            var input = ghostty_input_key_s()
            input.keycode = 9 // macOS virtual key code for V
            input.unshifted_codepoint = 118
            input.mods = GHOSTTY_MODS_CTRL
            input.action = GHOSTTY_ACTION_PRESS
            _ = ghostty_surface_key(surface, input)
            input.action = GHOSTTY_ACTION_RELEASE
            _ = ghostty_surface_key(surface, input)
        } else if let text = NSPasteboard.general.string(forType: .string) {
            text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
        }
    }
    private func binding(_ name: String) { if let surface { name.withCString { _ = ghostty_surface_binding_action(surface, $0, UInt(name.utf8.count)) } } }
    private func selectionMods(_ event: NSEvent) -> ghostty_input_mods_e {
        // Shift bypasses TUI mouse capture. Ghostty strips it for link matching
        // only when capture is active; adding it to an uncaptured ⌘-click
        // prevents both detected URLs and OSC 8 hyperlinks from matching.
        let captured = surface.map { ghostty_surface_mouse_captured($0) } ?? false
        let local = selectingLocally || !canType() || event.modifierFlags.contains(.command)
        let needsShift = local && (captured || !event.modifierFlags.contains(.command))
        return ghostty_input_mods_e(rawValue: mods(event).rawValue | (needsShift ? GHOSTTY_MODS_SHIFT.rawValue : 0))
    }
    override func mouseMoved(with event: NSEvent) {
        guard let surface else { return }; let p = convert(event.locationInWindow, from: nil)
        guard selectingLocally || canType() || event.modifierFlags.contains(.command) || !ghostty_surface_mouse_captured(surface) else { return }
        ghostty_surface_mouse_pos(surface, p.x, p.y, selectionMods(event))
    }
    override func flagsChanged(with event: NSEvent) {
        // Refresh hover when Command changes without requiring pointer movement.
        guard let surface, let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        ghostty_surface_mouse_pos(surface, point.x, point.y, selectionMods(event))
    }
    override func mouseExited(with event: NSEvent) { hoveredLink = nil }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // Let a mouse-aware TUI own ordinary clicks/drags (including text-aware
        // selection). Shift explicitly selects terminal cells; Command still
        // opens terminal links, and disconnected/ended views remain local.
        // Clear old terminal selection without extending it on an ordinary click.
        if !event.modifierFlags.contains(.shift), let surface { _ = ghostty_surface_clear_selection(surface) }
        selectingLocally = !canType() || event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command)
        mouseMoved(with: event)
        if !selectingLocally, let surface, ghostty_surface_mouse_captured(surface) { onInput?(.text) }
        if let surface { _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, selectionMods(event)) }
    }
    override func mouseUp(with event: NSEvent) {
        mouseMoved(with: event)
        if let surface { _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, selectionMods(event)) }
        selectingLocally = false
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        if !canType() { binding(event.scrollingDeltaY > 0 ? "scroll_page_up" : "scroll_page_down"); return }
        ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, event.hasPreciseScrollingDeltas ? 1 : 0)
    }
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        unmarkText()
        if textForKey != nil { textForKey?.append(text) }
        else if canType(), let surface { onInput?(.text); text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) } }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = NSMutableAttributedString(string: (string as? NSAttributedString)?.string ?? string as? String ?? "")
        if let surface { marked.string.withCString { ghostty_surface_preedit(surface, $0, UInt(marked.string.utf8.count)) } }
    }
    func unmarkText() { marked = NSMutableAttributedString(); if let surface { ghostty_surface_preedit(surface, nil, 0) } }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: marked.length) }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        if let surface { ghostty_surface_ime_point(surface, &x, &y, &width, &height) }
        return window?.convertToScreen(convert(NSRect(x: x, y: y, width: max(1, width), height: max(1, height)), to: nil)) ?? .zero
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    override func doCommand(by selector: Selector) { }
}

/// The Mac's `TerminalBackend`: each session's process runs inside a Ghostty surface.
/// Claude's process is the agent, started by the core (`launch`) or when its terminal
/// is shown; a Codex terminal is a TUI client the UI attaches. Either way the pool
/// tells the core when a process starts and ends.
@MainActor final class TerminalPool: ObservableObject, TerminalBackend {
    @Published private(set) var views: [String: EmbeddedTerminalView] = [:]
    @Published private(set) var errors: [String: String] = [:]
    private weak var model: Coordinator?
    private var attaching: [String: UUID] = [:]
    /// Which workspace window shows each session's terminal: a terminal view can
    /// be in one window only, so the window that opened it last has it (#166).
    @Published private(set) var hosts: [String: UUID] = [:]
    init(model: Coordinator) { self.model = model }
    func host(_ id: String, in window: UUID) { if hosts[id] != window { hosts[id] = window } }
    /// Whether `window` may show the terminal: it has it, or no window does.
    func shows(_ id: String, in window: UUID?) -> Bool { window == nil || hosts[id] == nil || hosts[id] == window }
    func release(_ window: UUID) { hosts = hosts.filter { $0.value != window } }
    func attach(_ session: Session) {
        Task { do { try await attachAndWait(session) } catch { errors[session.id] = error.localizedDescription } }
    }
    func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws { try await attachAndWait(session, plan: plan) }
    func isRunning(_ id: String) -> Bool { views[id].map { !$0.ended } ?? false || attaching[id] != nil }
    func screenText(_ id: String) -> String? { views[id]?.screenText() }
    func activeScreenText(_ id: String) -> String? { views[id]?.screenText(active: true) }
    func writeAgyInput(_ id: String, text: String) throws {
        guard let view = views[id] else { throw YmuxError.message("Antigravity's terminal isn't attached.") }
        try view.writeAgyInput(text)
    }
    func stop(_ id: String) { detach(id) }
    func stopAll() { detachAll() }
    /// `plan` is the core's when it launches Claude; otherwise (showing a Claude terminal)
    /// the pool asks the core for the same plan.
    func attachAndWait(_ session: Session, plan: (@MainActor () async throws -> LaunchPlan)? = nil) async throws {
        guard let model else { throw YmuxError.message("Session model unavailable") }
        if views[session.id]?.ended == true { detach(session.id) }
        if views[session.id] != nil { return }
        if attaching[session.id] != nil {
            while attaching[session.id] != nil { try await Task.sleep(nanoseconds: 50_000_000) }
            guard views[session.id] != nil else { throw YmuxError.message(errors[session.id] ?? "Terminal did not attach") }; return
        }
        let ticket = UUID(); attaching[session.id] = ticket
        defer { if attaching[session.id] == ticket { attaching[session.id] = nil } }
        let command: String, environment: [String: String]
        if session.provider.terminalHosted {
            let launch = try await (plan ?? { [weak model] in
                guard let model else { throw YmuxError.message("Session model unavailable") }
                return try await model.claudeLaunchPlan(session.id)
            })()
            guard attaching[session.id] == ticket else { throw YmuxError.message("Connection changed while attaching") }
            command = try model.shellCommand(for: launch, sessionID: session.id); environment = launch.environment
        } else {
            let hostID = model.host.record?.instanceID
            try await model.prepareTerminal(session.id)
            guard attaching[session.id] == ticket, model.host.record?.instanceID == hostID else { throw YmuxError.message("Connection changed while attaching") }
            command = try model.embeddedTerminalCommand(session.id)
            environment = await model.loadTerminalEnvironment()
        }
        let view = try EmbeddedTerminalView(command: command, cwd: session.workspace, provider: session.provider, environment: environment)
        view.canType = { [weak model, weak view] in view?.window != nil && view?.ended == false && model?.ui.selectedID == session.id && model?.state.sessions.first(where: { $0.id == session.id })?.archived == false && (session.provider.terminalHosted || model?.client.connected == true) }
        // Every provider's: ymux doesn't prompt the goal manager over what the user may be typing (#393).
        view.onInput = { [weak model] kind in model?.noteTerminalInput(session.id, kind) }
        view.onExit = { [weak self, weak view] status in
            guard let self, let view, self.views[session.id] === view else { return }
            self.model?.terminalEnded(session.id, exit: TerminalExit(status: status, output: view.screenText()))
            let detail = status.map { " (exit \($0))" } ?? ""
            self.errors[session.id] = "Terminal exited\(detail). Its output is retained below."
        }
        views[session.id] = view; errors[session.id] = nil
        model.terminalStarted(session.id)
    }
    /// Closes the session's terminal; for Claude that ends the agent's process. Reports it
    /// to the core whether or not anything was attached, as before. Doesn't wait for the
    /// process to exit (the core waits before another start) or for Ghostty (#481).
    func detach(_ id: String) {
        attaching[id] = nil
        let view = views.removeValue(forKey: id)
        model?.terminalEnded(id, exit: nil)
        view?.close()
    }
    /// Whether `detach` has anything to undo for this session.
    func isAttached(_ id: String) -> Bool { views[id] != nil || attaching[id] != nil || model?.embeddedAttachments.contains(id) == true }
    func detachAll() { attaching.removeAll(); for id in Array(views.keys) { detach(id) } }
    /// Kept alive so their deinit never frees a surface while quitting.
    private var abandoned: [EmbeddedTerminalView] = []
    /// Quit: `detach`'s bookkeeping without closing any Ghostty surface. Freeing
    /// all terminals in one pass on the main thread could deadlock (#208) or wait
    /// on a stalled GPU (#481); the process's exit hangs up every terminal anyway.
    func releaseAllForQuit() {
        attaching.removeAll()
        for id in Array(views.keys) {
            if let view = views.removeValue(forKey: id) { view.abandonForQuit(); abandoned.append(view) }
            model?.terminalEnded(id, exit: nil)
        }
    }
    /// The user kept ymux running after a failed quit: close what quit released.
    func closeAbandoned() { let views = abandoned; abandoned.removeAll(); views.forEach { $0.close() } }
}
struct TerminalSurface: NSViewRepresentable {
    let terminal: EmbeddedTerminalView
    /// Read when mounting: only the window that has the terminal takes it, so a
    /// window losing it can't pull it back while SwiftUI updates both (#166).
    var owns: () -> Bool = { true }
    func makeNSView(context: Context) -> NSStackView {
        let host = NSStackView(); host.orientation = .vertical; host.alignment = .leading
        host.spacing = 0; host.distribution = .fill; host.detachesHiddenViews = true
        mount(host); return host
    }
    func updateNSView(_ host: NSStackView, context: Context) { mount(host) }
    private func mount(_ host: NSStackView) {
        guard terminal.superview !== host, owns() else { return }
        host.arrangedSubviews.forEach { host.removeArrangedSubview($0); $0.removeFromSuperview() }
        for view in [terminal.findBar, terminal] {
            view.removeFromSuperview(); view.translatesAutoresizingMaskIntoConstraints = false
            host.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: host.widthAnchor).isActive = true
        }
        terminal.setContentHuggingPriority(.defaultLow, for: .vertical)
        terminal.findBar.setContentHuggingPriority(.required, for: .vertical)
    }
    static func dismantleNSView(_ view: NSStackView, coordinator: ()) {
        // The terminal may already be in another window's host (#166); leave it there.
        view.arrangedSubviews.forEach { view.removeArrangedSubview($0); if $0.superview === view { $0.removeFromSuperview() } }
    }
}
