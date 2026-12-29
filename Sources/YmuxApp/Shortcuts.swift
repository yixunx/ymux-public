import AppKit
import SwiftUI
import YmuxCore

extension Notification.Name {
    /// The user changed a keyboard shortcut (#519), after `Shortcuts.shared` has it.
    static let shortcutsChanged = Notification.Name("ymuxShortcutsChanged")
}

/// The keyboard shortcuts in effect (#519): the defaults with the user's changes from settings. Menus, key
/// handling, tooltips and key hints all ask here, so none of them can show or take an old key. A view's body
/// that reads it redraws when a shortcut changes.
@MainActor @Observable final class Shortcuts {
    static let shared = Shortcuts()
    private(set) var overrides = ShortcutOverrides()
    /// Menu bar shortcuts the workspace window leaves to the menu even when a web view or terminal has the
    /// keyboard: the navigation ones, and each one the user chose, which may be a key those views use.
    @ObservationIgnored private var menuFirst: [KeyCombo] = Shortcuts.menuFirst(ShortcutOverrides())

    func apply(_ settings: YmuxCore.Settings) {
        let new = settings.shortcuts
        guard new != overrides else { return }
        overrides = new
        menuFirst = Self.menuFirst(new)
        NotificationCenter.default.post(name: .shortcutsChanged, object: self)
    }

    /// Saves a change from Settings and puts it in effect everywhere.
    static func save(to model: Coordinator, _ change: (inout YmuxCore.Settings) -> Void) {
        var settings = model.state.settings
        change(&settings)
        model.state.settings.keyboardShortcuts = settings.keyboardShortcuts
        model.state.settings.globalHotkey = settings.globalHotkey
        model.saveUI()
        shared.apply(settings)
        GlobalHotkeyController.shared.apply(settings.hotkey)
    }

    private static func menuFirst(_ overrides: ShortcutOverrides) -> [KeyCombo] {
        let navigation: Set<ShortcutAction> = [.nextSidebarItem, .previousSidebarItem, .nextNeedsYou, .previousNeedsYou, .askAside]
        return ShortcutAction.allCases.filter { $0.isInMenuBar && (navigation.contains($0) || overrides.isCustomized($0)) }.compactMap(overrides.combo)
    }
    static func prefersMainMenu(_ event: NSEvent) -> Bool {
        // Typed text never gets this far: a menu shortcut has ⌘ or ⌃, or is a function key.
        guard event.type == .keyDown, !event.modifierFlags.isDisjoint(with: [.command, .control, .function]) else { return false }
        let press = event.keyPress
        return shared.menuFirst.contains(where: press.matches)
    }

    // MARK: What a view shows and a key handler asks

    static func combo(_ action: ShortcutAction) -> KeyCombo? { shared.overrides.combo(action) }
    /// "⇧⌘J", or nil when the action has no shortcut.
    static func keys(_ action: ShortcutAction) -> String? { combo(action)?.display }
    /// "New goal (⌘N)" for a tooltip; just the text when there's no shortcut.
    static func help(_ text: String, _ action: ShortcutAction) -> String { text + hint(action) }
    /// " (⌘N)", or nothing.
    static func hint(_ action: ShortcutAction) -> String { keys(action).map { " (\($0))" } ?? "" }
    /// The keys of several actions, without those that have none: "⌘B · ⇧⌘K".
    static func list(_ actions: ShortcutAction...) -> String? {
        let keys = actions.compactMap(keys)
        return keys.isEmpty ? nil : keys.joined(separator: " · ")
    }
    static func matches(_ event: NSEvent, _ action: ShortcutAction) -> Bool { combo(action).map(event.keyPress.matches) ?? false }
    static func button(_ action: ShortcutAction) -> KeyboardShortcut? {
        combo(action).map { KeyboardShortcut(KeyEquivalent(Character($0.menuKey)), modifiers: $0.eventModifiers) }
    }
    /// The review page's action for a key, when its page has the keyboard and nothing is being typed.
    static func review(_ event: NSEvent) -> ShortcutAction? {
        var press = event.keyPress
        let actions = ShortcutAction.allCases.filter { $0.scope == .review }
        if let action = actions.first(where: { combo($0).map(press.matches) ?? false }) { return action }
        // ⇧C comments too, as it did before keys could be changed.
        press.shift = false; press.typed = press.key
        return combo(.reviewComment).map(press.matches) == true ? .reviewComment : nil
    }
}

extension ShortcutAction {
    /// Run by a menu bar item, rather than by a page, a button or a text box.
    var isInMenuBar: Bool {
        switch self {
        case .backArrow, .forwardArrow, .openCreatedGoal, .send: false
        default: group != .review
        }
    }
}

extension KeyCombo {
    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if command { flags.insert(.command) }; if option { flags.insert(.option) }
        if control { flags.insert(.control) }; if shift { flags.insert(.shift) }
        return flags
    }
    var eventModifiers: SwiftUI.EventModifiers {
        var flags: SwiftUI.EventModifiers = []
        if command { flags.insert(.command) }; if option { flags.insert(.option) }
        if control { flags.insert(.control) }; if shift { flags.insert(.shift) }
        return flags
    }
}

extension NSEvent {
    var keyPress: KeyStroke {
        let flags = modifierFlags
        let typed = charactersIgnoringModifiers ?? ""
        var key = KeyCombo.name(forKeyCode: keyCode) ?? characters(byApplyingModifiers: [])?.lowercased() ?? typed.lowercased()
        // A layout without Latin letters has them with ⌘ held, as menu shortcuts use.
        if key.unicodeScalars.first.map({ $0.value > 0x7F }) == true, key.count == 1,
           let latin = characters(byApplyingModifiers: .command)?.lowercased(), latin.unicodeScalars.first.map({ $0.value < 0x7F }) == true { key = latin }
        if key.isEmpty { key = typed.lowercased() }
        return KeyStroke(key: key, typed: typed, command: flags.contains(.command), option: flags.contains(.option), control: flags.contains(.control), shift: flags.contains(.shift))
    }
}

extension NSMenuItem {
    func setShortcut(_ combo: KeyCombo?) {
        let key = combo?.menuKey ?? "", modifiers = combo?.modifierFlags ?? []
        if keyEquivalent != key { keyEquivalent = key }
        if !key.isEmpty, keyEquivalentModifierMask != modifiers { keyEquivalentModifierMask = modifiers }
    }
}
