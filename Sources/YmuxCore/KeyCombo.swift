import Foundation

/// A key with its modifiers, as a shortcut is saved and shown (#519).
///
/// `key` is the character the key types without modifiers ("j", "/"), or a name for a key that
/// doesn't type one ("left", "tab", "f5"). It follows the keyboard layout, as menu bar shortcuts do.
public struct KeyCombo: Hashable, Sendable {
    public var key: String
    public var command: Bool, option: Bool, control: Bool, shift: Bool

    public init(_ key: String, command: Bool = false, option: Bool = false, control: Bool = false, shift: Bool = false) {
        self.key = key.count == 1 ? key.lowercased() : key
        self.command = command; self.option = option; self.control = control; self.shift = shift
    }

    // MARK: Saved text

    /// "shift+cmd+j": how settings keep it.
    public var text: String {
        [control ? "ctrl" : nil, option ? "opt" : nil, shift ? "shift" : nil, command ? "cmd" : nil, key].compactMap { $0 }.joined(separator: "+")
    }

    /// Reads `text`, and the ways people write one: "cmd+k", "⌘K", "⇧⌘J", "command shift p".
    public init?(_ text: String) {
        guard let parsed = Self.parse(text), let key = parsed.key else { return nil }
        self = KeyCombo(key, command: parsed.command, option: parsed.option, control: parsed.control, shift: parsed.shift)
    }

    /// What a search field's text says about keys. `key` is nil when it only names modifiers.
    struct Parsed { var key: String?; var command = false, option = false, control = false, shift = false }

    static func parse(_ text: String) -> Parsed? {
        var parsed = Parsed()
        var rest = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !rest.isEmpty else { return nil }
        // "+" is both the separator and a key.
        if rest == "+" || rest.hasSuffix("++") || rest.hasSuffix(" +") || (rest.count > 1 && rest.hasSuffix("+") && modifierSymbols[rest[rest.index(rest.endIndex, offsetBy: -2)]] != nil) {
            parsed.key = "+"; rest.removeLast()
        }
        for token in rest.split(whereSeparator: { $0 == "+" || $0 == " " }) {
            var token = Substring(token)
            while let first = token.first, let modifier = modifierSymbols[first] {
                set(modifier, in: &parsed); token = token.dropFirst()
            }
            // The variation selectors that follow some pasted symbols say nothing.
            token = token.drop { $0.unicodeScalars.allSatisfy { $0.value == 0xFE0E || $0.value == 0xFE0F } }
            if token.isEmpty { continue }
            if let modifier = modifierNames[String(token)] { set(modifier, in: &parsed); continue }
            guard parsed.key == nil, let key = keyNames[String(token)] ?? (token.count == 1 ? String(token) : nil) else { return nil }
            parsed.key = key
        }
        guard parsed.key != nil || parsed.command || parsed.option || parsed.control || parsed.shift else { return nil }
        return parsed
    }
    private enum Modifier { case command, option, control, shift }
    private static let modifierSymbols: [Character: Modifier] = ["⌘": .command, "⌥": .option, "⌃": .control, "⇧": .shift]
    private static let modifierNames: [String: Modifier] = [
        "cmd": .command, "command": .command, "opt": .option, "option": .option, "alt": .option,
        "ctrl": .control, "control": .control, "shift": .shift]
    private static func set(_ modifier: Modifier, in parsed: inout Parsed) {
        switch modifier {
        case .command: parsed.command = true
        case .option: parsed.option = true
        case .control: parsed.control = true
        case .shift: parsed.shift = true
        }
    }

    // MARK: Keys without a character

    private struct Named { let name: String, symbol: String, code: UInt16, menu: UInt32; var aliases: [String] = [] }
    private static let named: [Named] = [
        Named(name: "return", symbol: "↩", code: 36, menu: 0x0D, aliases: ["enter", "⏎"]),
        Named(name: "tab", symbol: "⇥", code: 48, menu: 0x09),
        Named(name: "space", symbol: "Space", code: 49, menu: 0x20, aliases: ["spacebar"]),
        Named(name: "delete", symbol: "⌫", code: 51, menu: 0x08, aliases: ["backspace"]),
        Named(name: "escape", symbol: "Esc", code: 53, menu: 0x1B, aliases: ["esc", "⎋"]),
        Named(name: "forwarddelete", symbol: "⌦", code: 117, menu: 0xF728),
        Named(name: "home", symbol: "↖", code: 115, menu: 0xF729),
        Named(name: "end", symbol: "↘", code: 119, menu: 0xF72B),
        Named(name: "pageup", symbol: "⇞", code: 116, menu: 0xF72C),
        Named(name: "pagedown", symbol: "⇟", code: 121, menu: 0xF72D),
        Named(name: "left", symbol: "←", code: 123, menu: 0xF702), Named(name: "right", symbol: "→", code: 124, menu: 0xF703),
        Named(name: "down", symbol: "↓", code: 125, menu: 0xF701), Named(name: "up", symbol: "↑", code: 126, menu: 0xF700),
    ] + [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90].enumerated().map { index, code in
        Named(name: "f\(index + 1)", symbol: "F\(index + 1)", code: UInt16(code), menu: 0xF704 + UInt32(index))
    }
    private static let byName = Dictionary(uniqueKeysWithValues: named.map { ($0.name, $0) })
    private static let byCode: [UInt16: String] = Dictionary(uniqueKeysWithValues: named.map { ($0.code, $0.name) }).merging([76: "return"]) { a, _ in a }
    private static let keyNames: [String: String] = Dictionary(named.flatMap { key in ([key.name, key.symbol.lowercased()] + key.aliases).map { ($0, key.name) } }, uniquingKeysWith: { a, _ in a })

    /// The name of a key that types no character, by its hardware code (kVK_*); nil for the others.
    public static func name(forKeyCode code: UInt16) -> String? { byCode[code] }
    public var isFunctionKey: Bool { key.count > 1 && key.first == "f" && Int(key.dropFirst()) != nil }
    var isNamed: Bool { Self.byName[key] != nil }

    // MARK: Shown and in menus

    /// "⇧⌘J", in the menus' order.
    public var display: String { pieces.joined() }
    /// One per key cap: "⇧", "⌘", "J".
    public var pieces: [String] {
        modifierSymbols.map(String.init) + [Self.byName[key]?.symbol ?? (key == "-" ? "−" : key.uppercased())]
    }
    /// "⇧⌘", without the key.
    public var modifierSymbols: String { (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") }
    /// `NSMenuItem.keyEquivalent`, and SwiftUI's `KeyEquivalent`.
    public var menuKey: String { Self.byName[key].flatMap { Unicode.Scalar($0.menu) }.map { String(Character($0)) } ?? key }

    // MARK: Comparing

    /// The same keys written one way: "⌘+" is typed as ⇧⌘= on a US keyboard, and "?" as ⇧/.
    /// Conflicts compare this, so either spelling finds the other.
    public var canonical: KeyCombo {
        guard let base = Self.shifted[key] else { return self }
        var combo = self; combo.key = base; combo.shift = true
        return combo
    }
    private static let shifted: [String: String] = ["?": "/", "+": "=", "_": "-", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "~": "`",
                                                    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0"]
    static func isShiftedSymbol(_ key: String) -> Bool { shifted[key] != nil }
}

/// One key press: what it types with and without Shift, so it can match either way a shortcut names it.
public struct KeyStroke: Equatable, Sendable {
    /// The key as in `KeyCombo.key`.
    public var key: String
    /// What it types with Shift as pressed; "?" for ⇧/.
    public var typed: String
    public var command: Bool, option: Bool, control: Bool, shift: Bool
    public init(key: String, typed: String? = nil, command: Bool = false, option: Bool = false, control: Bool = false, shift: Bool = false) {
        self.key = key.count == 1 ? key.lowercased() : key; self.typed = typed ?? key
        self.command = command; self.option = option; self.control = control; self.shift = shift
    }

    public func matches(_ combo: KeyCombo) -> Bool {
        guard command == combo.command, option == combo.option, control == combo.control else { return false }
        if shift == combo.shift, key == combo.key { return true }
        // "?" and "+" are named by what Shift types, on any keyboard layout.
        return shift && !combo.shift && typed == combo.key && typed.lowercased() != key
    }

    /// The shortcut this press records: ⇧/ alone is "?", and with ⌘ it's ⇧⌘/ as in the menus.
    public var combo: KeyCombo {
        if shift, !command, !option, !control, KeyCombo.isShiftedSymbol(typed) { return KeyCombo(typed) }
        return KeyCombo(key, command: command, option: option, control: control, shift: shift)
    }
}
