import AppKit
import YmuxCore

/// What the Keyboard Shortcuts page does with key presses (#519): it records a new shortcut for one row, or
/// captures the keys to search for. While it does either, or asks about a conflict, it sees the window's keys
/// before the menus, the search field and the global hotkey do.
@MainActor final class ShortcutRecorder: ObservableObject {
    /// Keys the user chose that something else has, until they decide.
    struct Pending: Equatable {
        let target: ShortcutTarget, combo: KeyCombo, conflicts: [ShortcutConflict]
        /// The hotkey is saved by its hardware key.
        var hotkey: GlobalHotkey?
        /// The first of them that can't give up its keys.
        var fixed: String? { conflicts.lazy.compactMap { if case .fixed(let name) = $0 { name } else { nil } }.first }
        var canReplace: Bool { fixed == nil }
    }
    struct Problem: Equatable { let target: ShortcutTarget, text: String }

    @Published private(set) var target: ShortcutTarget? { didSet { listen() } }
    /// The modifiers held so far while recording: "⇧⌘".
    @Published private(set) var held = ""
    @Published private(set) var pending: Pending? { didSet { listen() } }
    @Published private(set) var problem: Problem?
    /// The search field takes the next keys instead of text.
    @Published private(set) var capturing = false { didSet { listen() } }
    @Published private(set) var captured: KeyCombo?
    @Published var text = ""

    private let model: Coordinator
    private var monitor: Any?
    /// The Settings window; keys in others aren't for the page. Closing it drops the page, which may not disappear
    /// first, and the global hotkey must work again.
    weak var window: NSWindow? { didSet { if window == nil { stop() } } }

    init(model: Coordinator) { self.model = model }

    var query: ShortcutQuery { capturing || captured != nil ? captured.map(ShortcutQuery.keys) ?? .text("") : .text(text) }

    // MARK: Recording

    func record(_ target: ShortcutTarget) {
        problem = nil; pending = nil; held = ""
        self.target = self.target == target ? nil : target
    }
    func cancel() { target = nil; pending = nil; problem = nil; held = "" }
    /// The page is gone or its window isn't key.
    func stop() { cancel(); capturing = false; captured = nil }

    func clear(_ target: ShortcutTarget) {
        cancel()
        save { settings in
            switch target {
            case .action(let action): settings.setShortcut(nil, for: action)
            case .globalHotkey: var key = settings.hotkey; key.enabled = false; settings.setHotkey(key)
            }
        }
    }
    /// Back to the default, asking first when something else has those keys now.
    func reset(_ target: ShortcutTarget) {
        cancel()
        switch target {
        case .action(let action):
            guard let combo = action.defaultCombo else { return save { $0.setShortcut(nil, for: action) } }
            choose(combo, for: target)
        case .globalHotkey:
            var key = GlobalHotkey.default; key.enabled = settings.hotkey.enabled
            choose(key)
        }
    }
    func resetAll() { cancel(); save { $0.resetShortcuts() } }
    func setHotkeyEnabled(_ on: Bool) {
        cancel()
        var key = settings.hotkey; key.enabled = on
        choose(key)
    }
    /// Takes the pending keys from whatever has them.
    func replace() {
        guard let pending, pending.canReplace else { return }
        cancel()
        apply(pending.combo, hotkey: pending.hotkey, to: pending.target)
    }

    private var settings: YmuxCore.Settings { model.state.settings }
    private func save(_ change: (inout YmuxCore.Settings) -> Void) { Shortcuts.save(to: model, change) }
    private func apply(_ combo: KeyCombo, hotkey: GlobalHotkey?, to target: ShortcutTarget) {
        save { settings in
            switch target {
            case .action(let action): settings.setShortcut(combo, for: action)
            case .globalHotkey: if let hotkey { settings.setHotkey(hotkey) }
            }
        }
    }
    private func choose(_ key: GlobalHotkey) {
        if key.enabled { choose(key.combo, hotkey: key, for: .globalHotkey) } else { save { $0.setHotkey(key) } }
    }
    private func choose(_ combo: KeyCombo, hotkey: GlobalHotkey? = nil, for target: ShortcutTarget) {
        let conflicts = settings.shortcutConflicts(combo, for: target)
        self.target = nil; held = ""; problem = nil
        if conflicts.isEmpty { apply(combo, hotkey: hotkey, to: target) }
        else { pending = Pending(target: target, combo: combo, conflicts: conflicts, hotkey: hotkey) }
    }

    // MARK: Searching by keys

    func toggleCapture() {
        cancel()
        capturing.toggle(); captured = nil; text = ""
    }
    /// Empties the search; capture mode stays for the next keys.
    func clearSearch() { captured = nil; text = "" }

    // MARK: Keys

    /// Whether the page takes the event, so nothing else gets it.
    func handle(_ event: NSEvent) -> Bool {
        let press = event.keyPress
        let plain = !press.command && !press.option && !press.control && !press.shift
        if event.type == .flagsChanged {
            if target != nil { held = KeyCombo("", command: press.command, option: press.option, control: press.control, shift: press.shift).modifierSymbols }
            return false
        }
        guard event.type == .keyDown else { return false }
        if let target {
            if event.isARepeat { return true }
            if plain, press.key == "escape" { cancel(); return true }
            if plain, press.key == "delete" || press.key == "forwarddelete" { clear(target); return true }
            let combo = press.combo
            switch target {
            case .action(let action):
                if let text = action.problem(with: combo) { problem = Problem(target: target, text: text) } else { choose(combo, for: target) }
            case .globalHotkey:
                let key = GlobalHotkey(enabled: true, keyCode: event.keyCode, key: GlobalHotkey.keyName(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? ""),
                                       command: press.command, option: press.option, control: press.control, shift: press.shift)
                if let text = key.problem { problem = Problem(target: target, text: text) } else { choose(key) }
            }
            return true
        }
        if pending != nil, plain, press.key == "escape" { cancel(); return true }
        if capturing {
            if event.isARepeat { return true }
            let combo = press.combo
            // Esc can be searched for, so a second one leaves.
            if combo == KeyCombo("escape"), captured == combo { toggleCapture() } else { captured = combo }
            return true
        }
        return false
    }

    private func listen() {
        let wanted = target != nil || pending != nil || capturing
        GlobalHotkeyController.shared.recording = target != nil || capturing
        if wanted, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                let taken = MainActor.assumeIsolated {
                    guard let self, event.window == nil || event.window === self.window else { return false }
                    return self.handle(event)
                }
                return taken ? nil : event
            }
        } else if !wanted, let monitor {
            NSEvent.removeMonitor(monitor); self.monitor = nil
        }
    }
}
