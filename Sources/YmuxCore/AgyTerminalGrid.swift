import Foundation

/// The visible cells needed to distinguish an empty agy editor from a draft.
/// TerminalStream parses controls once. Keep no scrollback and allocate only for
/// agy PTYs. A resize or alternate-screen change requires a fresh editor redraw.
struct AgyTerminalGrid: Sendable {
    private let width: Int, height: Int
    private var cells: [[Unicode.Scalar]]
    private var x = 0, y = 0, saved = (0, 0)
    private var partial: [UInt8] = []
    private var wrap = true

    init?(columns: Int, rows: Int) {
        guard (1...1000).contains(columns), (1...1000).contains(rows) else { return nil }
        width = columns; height = rows
        cells = Array(repeating: Array(repeating: " ", count: columns), count: rows)
    }

    var text: String {
        cells.map { String(String.UnicodeScalarView($0)).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }

    private var blank: [Unicode.Scalar] { Array(repeating: " ", count: width) }
    private mutating func down() {
        if y == height - 1 { cells.removeFirst(); cells.append(blank) }
        else { y += 1 }
    }
    private mutating func put(_ scalar: Unicode.Scalar) {
        if x == width {
            if wrap { x = 0; down() } else { x = width - 1 }
        }
        cells[y][x] = scalar
        x += 1
    }
    mutating func ground(_ byte: UInt8) {
        switch byte {
        case 8: x = max(0, x - 1)
        case 9: x = min(width - 1, (x / 8 + 1) * 8)
        case 10...12: down()
        case 13: x = 0
        case 32...126: put(Unicode.Scalar(byte))
        case 128...255:
            partial.append(byte)
            let count = partial[0] < 0xe0 ? 2 : partial[0] < 0xf0 ? 3 : 4
            guard partial.count >= count else { return }
            let scalar = String(decoding: partial, as: UTF8.self).unicodeScalars.first ?? "\u{fffd}"
            if !scalar.properties.isGraphemeExtend { put(scalar) }
        default: break
        }
        partial.removeAll(keepingCapacity: true)
    }

    mutating func escape(_ byte: UInt8) {
        switch Unicode.Scalar(byte) {
        case "7": saved = (x, y)
        case "8": (x, y) = saved
        case "D": down()
        case "E": x = 0; down()
        case "M":
            if y > 0 { y -= 1 } else { cells.removeLast(); cells.insert(blank, at: 0) }
        case "c": cells = Array(repeating: blank, count: height); x = 0; y = 0; wrap = true
        default: break
        }
    }

    mutating func csi(_ final: UInt8, marker: UInt8?, params: [Int?]) {
        let command = Unicode.Scalar(final)
        if marker == UInt8(ascii: "?"), command == "h" || command == "l" {
            if params.contains(7) { wrap = command == "h" }
            if params.contains(where: { $0 == 47 || $0 == 1047 || $0 == 1049 }) {
                cells = Array(repeating: blank, count: height); x = 0; y = 0
            }
        }
        guard marker == nil else { return }
        let p = params.first.flatMap { $0 } ?? 0
        let n = min(4096, max(1, p)), column = min(x, width - 1)
        switch command {
        case "A": y = max(0, y - n)
        case "B", "e": y = min(height - 1, y + n)
        case "C", "a": x = min(width - 1, x + n)
        case "D": x = max(0, x - n)
        case "E": y = min(height - 1, y + n); x = 0
        case "F": y = max(0, y - n); x = 0
        case "G", "`": x = min(width, n) - 1
        case "H", "f":
            y = min(height, n) - 1
            x = min(width, max(1, params.count > 1 ? params[1] ?? 1 : 1)) - 1
        case "d": y = min(height, n) - 1
        case "J", "K":
            if p == 0 || p == 1 || p == 2 {
                if command == "J" {
                    if p != 0 { for r in 0..<y { cells[r] = blank } }
                    if p != 1 { for r in (y + 1)..<height { cells[r] = blank } }
                }
                for i in (p == 0 ? column : 0)..<(p == 1 ? column + 1 : width) { cells[y][i] = " " }
            }
        case "X": for i in column..<min(width, column + n) { cells[y][i] = " " }
        case "P", "@":
            let count = min(n, width - column)
            if command == "P" { cells[y].removeSubrange(column..<(column + count)); cells[y].append(contentsOf: blank.prefix(count)) }
            else { cells[y].insert(contentsOf: blank.prefix(count), at: column); cells[y].removeLast(count) }
        case "L", "M", "S", "T":
            let start = command == "S" || command == "T" ? 0 : y
            for _ in 0..<min(n, height - start) {
                if command == "L" || command == "T" { cells.removeLast(); cells.insert(blank, at: start) }
                else { cells.remove(at: start); cells.append(blank) }
            }
        case "s": saved = (x, y)
        case "u": (x, y) = saved
        default: break
        }
    }
}
