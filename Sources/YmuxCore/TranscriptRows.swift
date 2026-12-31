import Foundation

/// A snapshot up to the opening file size. A writer may still be appending to the last line.
/// Only one line spans reads. Once an ignored Claude type is known we can discard even that.
struct TranscriptRows {
    private let file: FileHandle
    private var remaining: UInt64
    private var chunk = Data()
    private let claude: Bool
    private static let newline = Data([10])

    init(_ url: URL, claude: Bool) throws {
        file = try FileHandle(forReadingFrom: url)
        remaining = try file.seekToEnd()
        try file.seek(toOffset: 0)
        self.claude = claude
    }

    mutating func next() throws -> Object? {
        var line = Data(), skip = false
        while !chunk.isEmpty || remaining > 0 {
            if chunk.isEmpty {
                guard let data = try file.read(upToCount: Int(min(remaining, 128 * 1024))), !data.isEmpty else { break }
                remaining -= UInt64(data.count)
                chunk = data
            }
            let end = chunk.range(of: Self.newline)?.lowerBound
            if !skip {
                let part = chunk[..<(end ?? chunk.endIndex)]
                // Include a header split across a chunk boundary. Avoid rescanning a growing giant row.
                let checkHeader = line.count < 1024 || end != nil || remaining == 0
                if line.isEmpty { line = part } else { line.append(part) }
                if claude, checkHeader,
                   let type = Self.topLevelType(line), !["user", "assistant", "attachment", "system"].contains(type) {
                    skip = true
                    line = Data()
                }
            }
            if let end { chunk = chunk[(end + 1)...] } else { chunk = Data() }
            if end == nil && remaining > 0 { continue }
            if !skip, !line.isEmpty, let row = try? JSONSerialization.jsonObject(with: line) as? Object { return row }
            skip = false
            line = Data()
        }
        return nil
    }

    /// Look only at a top-level key, never a message block's type or a quoted example in tool output.
    /// Unknown, escaped or incomplete fields fall through to the real parser.
    private static func topLevelType(_ data: Data) -> String? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var depth = 0, i = 0
            while i < bytes.count {
                let byte = bytes[i]
                i += 1
                switch byte {
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
                case UInt8(ascii: "\""):
                    let start = i
                    while i < bytes.count {
                        if bytes[i] == UInt8(ascii: "\"") { break }
                        i += bytes[i] == UInt8(ascii: "\\") ? 2 : 1
                    }
                    guard i < bytes.count else { return nil }
                    let end = i
                    i += 1
                    guard depth == 1, end - start == 4, bytes[start..<end].elementsEqual("type".utf8) else { continue }
                    while i < bytes.count && bytes[i] <= 32 { i += 1 }
                    guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { continue }
                    i += 1
                    while i < bytes.count && bytes[i] <= 32 { i += 1 }
                    guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { return nil }
                    i += 1
                    let value = i
                    while i < bytes.count && i - value < 64 {
                        if bytes[i] == UInt8(ascii: "\\") { return nil }
                        if bytes[i] == UInt8(ascii: "\"") { return String(decoding: bytes[value..<i], as: UTF8.self) }
                        i += 1
                    }
                    return nil
                default: continue
                }
            }
            return nil
        }
    }
}
