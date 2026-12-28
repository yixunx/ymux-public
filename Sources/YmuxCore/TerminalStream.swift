import Foundation

/// Follows a terminal program's output as it streams: which terminal modes it has
/// set, and the recent text with escape sequences removed.
///
/// A viewer that attaches later (step 6's attach, docs/architecture.md) doesn't get
/// the bytes replayed. It gets `modePrelude`, the escape sequences that put a fresh
/// terminal into the same modes, and the program is asked to redraw (a resize).
/// So only the modes that change how keys, the mouse, paste and the screen behave
/// are tracked: DEC private modes, the kitty keyboard stack and keypad mode.
/// Sequences may arrive split across reads; the parser keeps its state between calls.
public struct TerminalStream: Sendable {
    /// DEC private modes worth restoring, with whether the terminal starts with them set.
    public static let trackedModes: [Int: Bool] = [
        1: false,                          // application cursor keys (DECCKM)
        25: true,                          // cursor visible
        47: false, 1047: false, 1049: false, // alternate screen
        1000: false, 1002: false, 1003: false, 1005: false, 1006: false, 1015: false, 1016: false, // mouse reporting and encodings
        1004: false,                       // focus events
        2004: false,                       // bracketed paste
        2031: false,                       // color scheme (light/dark) reports
    ]

    /// Modes the program set or reset away from the default (mode number → set).
    public private(set) var modes: [Int: Bool] = [:]
    /// The kitty keyboard protocol's stack of enhancement flags, innermost last.
    public private(set) var keyboardStack: [Int] = []
    /// The kitty keyboard flags in effect when nothing was pushed (`CSI = flags u`).
    public private(set) var keyboardBase = 0
    public private(set) var applicationKeypad = false

    /// How much plain text `text` keeps.
    public let tailLimit: Int
    var grid: AgyTerminalGrid?
    private var tail: [UInt8] = []
    /// The text column the tail's last line has reached, for cursor moves within a line.
    private var column = 0
    private enum State: Sendable { case ground, escape, csi, string, stringEscape }
    private var state = State.ground
    private var csi: [UInt8] = []

    public init(tailLimit: Int = 64 * 1024) { self.tailLimit = tailLimit }

    public mutating func feed(_ bytes: some Sequence<UInt8>) {
        for byte in bytes { feed(byte) }
        if tail.count > tailLimit { tail.removeFirst(tail.count - tailLimit) }
    }

    private mutating func feed(_ byte: UInt8) {
        switch state {
        case .ground:
            grid?.ground(byte)
            switch byte {
            case 0x1B: state = .escape
            case 0x0A: tail.append(0x0A); column = 0
            case 0x0D: column = 0
            case 0x09: tail.append(0x20); column += 1
            case 0x00..<0x20, 0x7F: break
            default:
                tail.append(byte)
                if byte & 0xC0 != 0x80 { column += 1 }  // not a UTF-8 continuation byte
            }
        case .escape:
            grid?.escape(byte)
            switch byte {
            case UInt8(ascii: "["): state = .csi; csi = []
            case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"): state = .string
            case UInt8(ascii: "="): applicationKeypad = true; state = .ground
            case UInt8(ascii: ">"): applicationKeypad = false; state = .ground
            case UInt8(ascii: "c"): reset(); state = .ground
            case 0x20...0x2F: break  // an intermediate (ESC ( B and the like): wait for the final byte
            default: state = .ground
            }
        case .csi:
            if (0x40...0x7E).contains(byte) { finishCSI(final: byte); state = .ground }
            else if csi.count < 64 { csi.append(byte) } else { state = .ground }
        case .string:
            if byte == 0x07 { state = .ground } else if byte == 0x1B { state = .stringEscape }
        case .stringEscape:
            state = byte == UInt8(ascii: "\\") ? .ground : .string
        }
    }

    private mutating func finishCSI(final: UInt8) {
        let marker = csi.first.flatMap { (0x3C...0x3F).contains($0) ? $0 : nil }
        let body = marker == nil ? csi[...] : csi.dropFirst()
        let params = String(decoding: body, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
        grid?.csi(final, marker: marker, params: params)
        switch (marker, final) {
        case (UInt8(ascii: "?"), UInt8(ascii: "h")), (UInt8(ascii: "?"), UInt8(ascii: "l")):
            for case let mode? in params {
                guard let initial = Self.trackedModes[mode] else { continue }
                let on = final == UInt8(ascii: "h")
                modes[mode] = on == initial ? nil : on
            }
        case (UInt8(ascii: ">"), UInt8(ascii: "u")):
            if keyboardStack.count < 32 { keyboardStack.append(params.first.flatMap { $0 } ?? 0) }
        case (UInt8(ascii: "<"), UInt8(ascii: "u")):
            keyboardStack.removeLast(min(keyboardStack.count, max(1, params.first.flatMap { $0 } ?? 1)))
        case (UInt8(ascii: "="), UInt8(ascii: "u")):
            let flags = params.first.flatMap { $0 } ?? 0, how = params.count > 1 ? params[1] ?? 1 : 1
            var current = keyboardStack.last ?? keyboardBase
            switch how { case 2: current |= flags; case 3: current &= ~flags; default: current = flags }
            if keyboardStack.isEmpty { keyboardBase = current } else { keyboardStack[keyboardStack.count - 1] = current }
        case (nil, UInt8(ascii: "H")), (nil, UInt8(ascii: "f")), (nil, UInt8(ascii: "E")):
            // A cursor jump starts a new line of text.
            if tail.last != 0x0A { tail.append(0x0A) }
            column = 0
        case (nil, UInt8(ascii: "C")), (nil, UInt8(ascii: "G")):
            // Moving the cursor right (C: by n, G: to column n) is how TUIs such as Claude
            // Code leave the spaces between words; a move back can't be shown in a tail.
            let n = min(400, max(1, params.first.flatMap { $0 } ?? 1))
            let spaces = final == UInt8(ascii: "C") ? n : max(0, n - 1 - column)
            tail.append(contentsOf: repeatElement(0x20, count: spaces)); column += spaces
        default: break
        }
    }

    private mutating func reset() { modes = [:]; keyboardStack = []; keyboardBase = 0; applicationKeypad = false }

    /// The escape sequences that put a fresh terminal into the current modes: the
    /// alternate screen first, then the other DEC modes, keypad and keyboard flags.
    public var modePrelude: String {
        var out = ""
        let screen = [1049, 1047, 47].filter { modes[$0] == true }
        for mode in screen { out += "\u{1B}[?\(mode)h" }
        for (mode, on) in modes.sorted(by: { $0.key < $1.key }) where !screen.contains(mode) { out += "\u{1B}[?\(mode)\(on ? "h" : "l")" }
        if applicationKeypad { out += "\u{1B}=" }
        if keyboardBase != 0 { out += "\u{1B}[=\(keyboardBase);1u" }
        for flags in keyboardStack { out += "\u{1B}[>\(flags)u" }
        return out
    }

    /// The recent output as text, at most `characters` long: escape sequences removed,
    /// cursor jumps turned into line breaks.
    public func text(characters: Int = 4000) -> String {
        String(String(decoding: tail, as: UTF8.self).suffix(characters))
    }
}
