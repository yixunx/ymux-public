import Foundation
import YmuxProtocol

extension HostAPI.TerminalAppearance {
    var isLight: Bool { WorkspaceTheme.classic.isLight(background) }
    var colorFGBG: String { isLight ? "0;15" : "15;0" }
    var report: Data { Data("\u{1B}[?997;\(isLight ? 2 : 1)n".utf8) }
    var backgroundReply: Data {
        let hex = Array(background)
        let rgb = stride(from: 0, to: 6, by: 2).map { String(hex[$0...$0 + 1]) }.map { $0 + $0 }.joined(separator: "/")
        return Data("\u{1B}]11;rgb:\(rgb)\u{1B}\\".utf8)
    }
}

/// A headless PTY's side of the color queries Claude's `auto` theme uses. Only enabled
/// after a Mac supplies its appearance. All other bytes pass through unchanged. Matching
/// is incremental and bounded, including when a read ends in the middle of a query.
struct TerminalAppearanceFilter {
    private var pending = Data()
    private static let queries = [
        "\u{1B}]11;?\u{07}", "\u{1B}]11;?\u{1B}\\",  // OSC 11 background
        "\u{1B}[?2031$p", "\u{1B}[?996n",            // mode support and current scheme
        "\u{1B}[?2031h", "\u{1B}[?2031l",           // host owns change notifications
        "\u{1B}[c", "\u{1B}[0c",                     // DA1: Claude's query queue flush sentinel
    ].map { Data($0.utf8) }

    mutating func output(_ bytes: Data, appearance: HostAPI.TerminalAppearance) -> (data: Data, reply: Data) {
        var reply = Data()
        let data = filter(bytes, matches: Self.queries) { index in
            switch index {
            case 0, 1: reply.append(appearance.backgroundReply)
            case 2: reply.append(Data("\u{1B}[?2031;2$y".utf8))
            case 3: reply.append(appearance.report)
            case 6, 7: reply.append(Data("\u{1B}[?1;2c".utf8))
            default: break
            }
        }
        return (data, reply)
    }
    private mutating func filter(_ bytes: Data, matches: [Data], matched: (Int) -> Void) -> Data {
        var result = Data()
        for byte in bytes {
            if pending.isEmpty && byte != 0x1B { result.append(byte); continue }
            pending.append(byte)
            if let i = matches.firstIndex(of: pending) { matched(i); pending.removeAll(keepingCapacity: true) }
            else if !matches.contains(where: { $0.starts(with: pending) }) {
                // The final ESC might start another query; don't lose that overlapping prefix.
                let restart = pending.count > 1 && pending.last == 0x1B
                if restart { result.append(pending.dropLast()); pending = Data([0x1B]) }
                else { result.append(pending); pending.removeAll(keepingCapacity: true) }
            }
        }
        return result
    }
}
