import Foundation

/// A shortcut that works from any app: it brings ymux forward, or hides it when
/// ymux is already in front (#139, as in xmux). The app registers it with Carbon,
/// which needs no Accessibility permission.
public struct GlobalHotkey: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// The hardware key code (kVK_*), independent of the keyboard layout.
    public var keyCode: UInt16
    /// What the key shows, for display only.
    public var key: String
    public var command: Bool, option: Bool, control: Bool, shift: Bool

    public init(enabled: Bool = true, keyCode: UInt16, key: String, command: Bool = false, option: Bool = false, control: Bool = false, shift: Bool = false) {
        self.enabled = enabled; self.keyCode = keyCode; self.key = key
        self.command = command; self.option = option; self.control = control; self.shift = shift
    }

    /// ⌃⇧Y, off until turned on in Settings.
    public static let `default` = GlobalHotkey(enabled: false, keyCode: 16, key: "Y", control: true, shift: true)

    /// In the standard menu order: ⌃⌥⇧⌘.
    public var display: String { (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key }

    /// Carbon's modifier mask (cmdKey, shiftKey, optionKey, controlKey).
    public var carbonModifiers: UInt32 { (command ? 0x100 : 0) | (shift ? 0x200 : 0) | (option ? 0x800 : 0) | (control ? 0x1000 : 0) }

    /// Why this combination can't be the hotkey, or nil when it can. A global
    /// hotkey takes the keys from every app, so it needs ⌃, or ⌘ with ⌥: ⌘ alone
    /// would take an app shortcut such as ⌘C, and ⌥ alone a typed character.
    public var problem: String? {
        if !control && !(command && option) { return "Use ⌃, or ⌘ with ⌥, so the shortcut doesn't take a key other apps need." }
        if Self.modifierKeys.contains(keyCode) { return "Add a key to the modifiers." }
        // ⌃Tab, ⌃Space and ⌃arrows belong to ymux, input sources and Mission Control.
        if control, !command, !option, [48, 49, 123, 124, 125, 126].contains(keyCode) { return "\(display) is used by macOS or ymux. Choose another key." }
        return nil
    }

    static let modifierKeys: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    /// A readable name for keys whose character isn't printable.
    public static func keyName(keyCode: UInt16, characters: String) -> String {
        let names: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤", 117: "⌦", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
                                       123: "←", 124: "→", 125: "↓", 126: "↑", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
                                       98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]
        if let name = names[keyCode] { return name }
        let text = characters.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return text.isEmpty ? "Key \(keyCode)" : text.uppercased()
    }
}
