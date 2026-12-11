import CoreFoundation
import Foundation

/// Slack's composer puts its rich clipboard text in Chromium custom data.
enum SlackDraftPaste {
    static let clipboardType = "org.chromium.web-custom-data"
    private static let maximumIndent = 8  // Quill's public indent format supports levels 1–8.
    private static let maximumLines = 16_384

    static func markdown(customData: Data, plain: String) -> String? {
        guard plain.utf16.count <= ChromiumCustomData.maximumBytes / 2,
              let json = ChromiumCustomData.slackDelta(in: customData),
              let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let document = value as? [String: Any], let ops = document["ops"] as? [[String: Any]],
              ops.count <= maximumLines, var lines = read(ops) else { return nil }

        let plainLines = plain.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // A Delta can carry its mandatory terminal newline when the plain selection does not.
        if lines.count == plainLines.count + 1, lines.last?.isEmpty == true { lines.removeLast() }
        if plainLines.count == lines.count + 1, plainLines.last?.isEmpty == true { lines.append(Line()) }
        guard lines.count == plainLines.count else { return nil }

        var order: [Int] = [], output = "", changed = false
        for (line, plainLine) in zip(lines, plainLines) {
            guard let match = line.align(to: plainLine) else { return nil }
            if let list = line.list {
                let depth = list.indent
                if order.count > depth + 1 { order.removeLast(order.count - depth - 1) }
                while order.count <= depth { order.append(0) }
                order[depth] = list.kind == .ordered ? order[depth] + 1 : 0
                if match.body.startIndex == plainLine.startIndex {
                    let marker = list.kind == .ordered ? "\(order[depth]). " : "- "
                    output += String(repeating: "    ", count: depth) + marker
                    changed = true
                } else {
                    let leading = plainLine.prefix { $0 == " " || $0 == "\t" }
                    let indentation = leading.reduce(0) { columns, character in
                        character == "\t" ? columns + 4 - columns % 4 : columns + 1
                    }
                    let missing = max(0, depth * 4 - indentation)
                    output += leading
                    output += String(repeating: " ", count: missing)
                    output += plainLine[leading.endIndex..<match.body.startIndex]
                    changed = changed || missing > 0
                }
            } else {
                order.removeAll(keepingCapacity: true)
            }
            if let markdown = PastedLinks.replacingLinks(in: match.body, indices: match.indices, links: match.links) {
                output += markdown
                changed = true
            } else {
                output += match.body
            }
            if plainLine.endIndex < plain.endIndex { output.append(plain[plainLine.endIndex]) }
        }
        return changed ? output : nil
    }

    private static func read(_ ops: [[String: Any]]) -> [Line]? {
        var lines = [Line()]
        for op in ops {
            guard op["delete"] == nil, op["retain"] == nil else { return nil }
            let attributes = op["attributes"] as? [String: Any] ?? [:]
            guard op["attributes"] == nil || op["attributes"] is [String: Any] else { return nil }
            let isMention = attributes["slackmention"] != nil
            if let text = op["insert"] as? String {
                let href = isMention ? nil : (attributes["link"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var start = text.startIndex
                for end in text.indices where text[end].isNewline {
                    lines[lines.count - 1].append(text[start..<end], href: href)
                    if let kind = (attributes["list"] as? String).flatMap(List.Kind.init(rawValue:)) {
                        let value = attributes["indent"] ?? 0
                        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                              let indent = value as? Int, (0...maximumIndent).contains(indent) else { return nil }
                        lines[lines.count - 1].list = List(kind: kind, indent: indent)
                    }
                    guard lines.count < maximumLines else { return nil }
                    lines.append(Line())
                    start = text.index(after: end)
                }
                lines[lines.count - 1].append(text[start...], href: href)
            } else if let embed = op["insert"] as? [String: Any], embed.count == 1 {
                if let mention = embed["slackmention"] as? [String: Any],
                   let label = mention["label"] as? String, !label.isEmpty {
                    guard !label.contains(where: \.isNewline) else { return nil }
                    lines[lines.count - 1].append(label[...], href: nil)
                } else {
                    lines[lines.count - 1].appendEmbed()
                }
            } else {
                return nil
            }
        }
        return lines
    }

    private struct List {
        enum Kind: String { case ordered, bullet }
        var kind: Kind
        var indent: Int
    }

    private struct TextGroup {
        var projected = ""
        var length = 0
        var links: [PastedLinks.Link] = []
        private var previousHref: String?

        mutating func append(_ text: Substring, href: String?) {
            guard !text.isEmpty else { return }
            let visible = text.filter { !$0.isWhitespace }
            let end = length + visible.count
            if end == length {
                if href != previousHref { previousHref = nil }
                return
            }
            if let href, !href.isEmpty {
                if href == previousHref, let last = links.indices.last {
                    links[last].range = links[last].range.lowerBound..<end
                } else {
                    links.append(.init(range: length..<end, href: href))
                }
            }
            projected += visible
            length = end
            previousHref = href
        }
    }

    private struct Line {
        var groups = [TextGroup()]
        var list: List?
        var isEmpty: Bool { groups.count == 1 && groups[0].length == 0 && list == nil }

        mutating func append(_ text: Substring, href: String?) {
            groups[groups.count - 1].append(text, href: href)
        }

        mutating func appendEmbed() {
            // Adjacent opaque embeds can use one gap in the plain flavor.
            if groups.count == 1 || groups[groups.count - 1].length > 0 { groups.append(TextGroup()) }
        }

        private static let listMarker = try! NSRegularExpression(pattern: #"^[^\S\r\n]*(?:[•◦▪‣⁃●*+-]|[0-9]+[.)])[^\S\r\n]+"#)
        typealias Match = (body: Substring, indices: [String.Index], links: [PastedLinks.Link])

        func align(to plain: Substring) -> Match? {
            let complete = match(plain)
            guard list != nil,
                  let marker = Self.listMarker.firstMatch(in: String(plain), range: NSRange(plain.startIndex..., in: plain)),
                  let range = Range(marker.range, in: plain),
                  let withoutMarker = match(plain[range.upperBound...]) else { return complete }
            // If an opaque embed could have supplied the marker, either alignment
            // would be possible. Keep the original paste rather than add a duplicate.
            return complete == nil ? withoutMarker : nil
        }

        private func match(_ body: Substring) -> Match? {
            let indices = body.indices.filter { !body[$0].isWhitespace }
            let projection = String(indices.map { body[$0] })
            guard projection.count == indices.count,
                  let starts = matchingStarts(in: projection) else { return nil }
            let links = zip(starts, groups).flatMap { start, group in
                group.links.map { PastedLinks.Link(range: (start + $0.range.lowerBound)..<(start + $0.range.upperBound), href: $0.href) }
            }
            return (body, indices, links)
        }

        private func matchingStarts(in plain: String) -> [Int]? {
            guard let first = groups.first, let last = groups.last else { return nil }
            if groups.count == 1 { return first.length == plain.count && first.projected == plain ? [0] : nil }

            // Embeds are represented by gaps. Only use the plain flavor if the
            // surrounding text locates every gap in exactly one way.
            guard let head = plain.index(plain.startIndex, offsetBy: first.length, limitedBy: plain.endIndex),
                  let tail = plain.index(plain.endIndex, offsetBy: -last.length, limitedBy: head),
                  plain[..<head] == first.projected, plain[tail...] == last.projected else { return nil }
            let middle = groups.dropFirst().dropLast()
            var ranges: [Range<String.Index>] = [], cursor = head
            for group in middle {
                guard let found = plain.range(of: group.projected, options: .literal, range: cursor..<tail) else { return nil }
                ranges.append(found)
                cursor = found.upperBound
            }
            cursor = tail
            for (group, found) in zip(middle, ranges).reversed() {
                guard plain.range(of: group.projected, options: [.literal, .backwards], range: head..<cursor) == found else { return nil }
                cursor = found.lowerBound
            }

            var starts = [0], offset = first.length
            cursor = head
            for (group, found) in zip(middle, ranges) {
                let gap = plain.distance(from: cursor, to: found.lowerBound)
                guard plain.index(cursor, offsetBy: gap) == found.lowerBound,
                      plain.index(found.lowerBound, offsetBy: group.length, limitedBy: tail) == found.upperBound else { return nil }
                starts.append(offset + gap)
                offset += gap + group.length
                cursor = found.upperBound
            }
            starts.append(plain.count - last.length)
            return starts
        }
    }
}

/// Chromium's clipboard pickle is a length-prefixed map with four-byte alignment.
private struct ChromiumCustomData {
    static let maximumBytes = 2 * 1024 * 1024
    private let bytes: UnsafeRawBufferPointer
    private var offset = 0

    static func slackDelta(in data: Data) -> String? {
        guard data.count >= 8, data.count <= maximumBytes, data.count.isMultiple(of: 4) else { return nil }
        return data.withUnsafeBytes { bytes in
            var reader = Self(bytes: bytes)
            guard reader.readUInt32() == bytes.count - 4,
                  let count = reader.readUInt32() else { return nil }
            // Other entries are skipped, so a type Slack adds later doesn't turn this off.
            var delta: String?
            for _ in 0..<count {
                guard let type = reader.readString(), let value = reader.readString() else { return nil }
                if type == "slack/texty" {
                    guard delta == nil else { return nil }
                    delta = value
                }
            }
            return reader.offset == bytes.count ? delta : nil
        }
    }

    private mutating func readUInt32() -> Int? {
        guard bytes.count - offset >= 4 else { return nil }
        let value = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        offset += 4
        return Int(value)
    }

    private mutating func readString() -> String? {
        guard let units = readUInt32(), units <= (bytes.count - offset) / 2 else { return nil }
        let end = offset + units * 2
        let aligned = end + (units.isMultiple(of: 2) ? 0 : 2)
        guard aligned <= bytes.count, bytes[end..<aligned].allSatisfy({ $0 == 0 }) else { return nil }
        let data = Data(bytes[offset..<end])
        offset = aligned
        return String(data: data, encoding: .utf16LittleEndian)
    }
}
