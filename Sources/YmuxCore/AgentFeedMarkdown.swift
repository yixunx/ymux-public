import Foundation

/// Pure Foundation-only Markdown block & inline parser for native feed prose rendering.
/// Splits fenced code blocks into standalone segments (so the UI can render them with
/// horizontal scrolling) while preserving paragraphs, headings, ordered/unordered lists,
/// blockquotes, inline code, bold, italic, strikethrough, and clickable links.
public enum FeedMarkdown {
    public enum Inline: Equatable, Sendable {
        case text(String)
        case promptTag(String)
        case code(String)
        case strong([Inline])
        case emphasis([Inline])
        case strikethrough([Inline])
        case link(label: [Inline], destination: String)
    }

    public enum Block: Equatable, Sendable {
        case paragraph([Inline])
        case promptGap
        case promptList(marker: String, depth: Int, inlines: [Inline])
        case heading(level: Int, inlines: [Inline])
        case listItem(ordered: Bool, ordinal: Int, depth: Int, inlines: [Inline])
        case blockquote([Inline])
        case thematicBreak
        case table(Table)
    }

    public struct Table: Equatable, Sendable {
        public enum Alignment: Equatable, Sendable { case leading, center, trailing }
        /// One for each column; every row has as many cells.
        public var alignments: [Alignment]
        public var header: [[Inline]]
        public var rows: [[[Inline]]]
    }

    public enum Segment: Equatable, Sendable {
        case prose([Block])
        case codeBlock(language: String?, code: String)
    }

    public static func parse(_ source: String) -> [Segment] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var segments: [Segment] = []
        var currentBlocks: [Block] = []
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            paragraphBuffer.removeAll(keepingCapacity: true)
            currentBlocks.append(.paragraph(parseInlines(joined)))
        }

        func flushProse() {
            flushParagraph()
            guard !currentBlocks.isEmpty else { return }
            segments.append(.prose(currentBlocks))
            currentBlocks.removeAll(keepingCapacity: true)
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Fenced code block (``` or ~~~)
            if let fence = parseOpeningFence(line) {
                flushProse()
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if isClosingFence(lines[i], char: fence.char, minLength: fence.length) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                segments.append(.codeBlock(
                    language: fence.language.split(whereSeparator: \.isWhitespace).first.map(String.init),
                    code: codeLines.joined(separator: "\n")
                ))
                continue
            }

            // 2. Blank line ends paragraph
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // 3. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                flushParagraph()
                currentBlocks.append(.thematicBreak)
                i += 1
                continue
            }

            // 4. ATX Heading (# ... ######)
            if let heading = parseHeading(trimmed) {
                flushParagraph()
                currentBlocks.append(.heading(level: heading.level, inlines: parseInlines(heading.text)))
                i += 1
                continue
            }

            // 5. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var content = String(qt.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    i += 1
                }
                currentBlocks.append(.blockquote(parseInlines(quoteLines.joined(separator: "\n"))))
                continue
            }

            // 6. Ordered / Unordered list item
            if let listItem = parseListItem(line) {
                flushParagraph()
                var itemLines = [listItem.text]
                i += 1
                // Continuation lines indented past list marker
                while i < lines.count {
                    let next = lines[i]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty { break }
                    if parseOpeningFence(next) != nil || parseHeading(nextTrimmed) != nil || parseListItem(next) != nil || nextTrimmed.hasPrefix(">") || isThematicBreak(nextTrimmed) {
                        break
                    }
                    let nextIndent = leadingSpaceCount(next)
                    if nextIndent >= listItem.indent + 2 {
                        itemLines.append(nextTrimmed)
                        i += 1
                    } else {
                        break
                    }
                }
                currentBlocks.append(.listItem(
                    ordered: listItem.ordered,
                    ordinal: listItem.ordinal,
                    depth: listItem.depth,
                    inlines: parseInlines(itemLines.joined(separator: " "))
                ))
                continue
            }

            // 7. Table: a header row and, right under it, the row of dashes
            if i + 1 < lines.count, let alignments = tableAlignments(lines[i + 1]), line.contains("|"), tableCells(line).count == alignments.count {
                flushParagraph()
                func row(_ line: String) -> [[Inline]] {
                    let cells = tableCells(line)
                    return alignments.indices.map { $0 < cells.count ? parseInlines(cells[$0]) : [] }
                }
                var table = Table(alignments: alignments, header: row(line), rows: [])
                i += 2
                while i < lines.count, lines[i].contains("|"), parseOpeningFence(lines[i]) == nil {
                    table.rows.append(row(lines[i])); i += 1
                }
                currentBlocks.append(.table(table))
                continue
            }

            // 8. Regular paragraph line
            paragraphBuffer.append(line)
            i += 1
        }

        flushProse()
        return segments
    }

    // MARK: - Block Parsers

    private static func leadingSpaceCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 4 }
            else { break }
        }
        return count
    }

    private static func parseOpeningFence(_ line: String) -> (char: Character, length: Int, language: String)? {
        let indent = leadingSpaceCount(line)
        guard indent <= 3 else { return nil }
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var len = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == first {
            len += 1
            idx = trimmed.index(after: idx)
        }
        guard len >= 3 else { return nil }
        let info = trimmed[idx...].trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") { return nil } // inline code, not fence
        return (first, len, info)
    }

    private static func isClosingFence(_ line: String, char: Character, minLength: Int) -> Bool {
        let indent = leadingSpaceCount(line)
        guard indent <= 3 else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= minLength else { return false }
        return trimmed.allSatisfy { $0 == char }
    }

    /// The cells of a table's row. As in GitHub's Markdown, `|` separates cells also inside code, unless escaped.
    private static func tableCells(_ line: String, prompt: Bool = false) -> [String] {
        var cells = [""], escaped = false
        for ch in line.trimmingCharacters(in: .whitespaces) {
            if escaped { cells[cells.count - 1] += !prompt && ch == "|" ? "|" : "\\" + String(ch); escaped = false }
            else if ch == "\\" { escaped = true }
            else if ch == "|" { cells.append("") }
            else { cells[cells.count - 1].append(ch) }
        }
        if escaped { cells[cells.count - 1] += "\\" }
        if cells.count > 1, cells[0].allSatisfy(\.isWhitespace) { cells.removeFirst() }
        if cells.count > 1, cells[cells.count - 1].allSatisfy(\.isWhitespace) { cells.removeLast() }
        if prompt { return cells.map { $0.trimmingCharacters(in: .whitespaces) } }
        return cells.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "<br ?/?>", with: "\u{2028}", options: [.regularExpression, .caseInsensitive]) }
    }
    /// The columns, when this is the row of dashes under a table's header.
    private static func tableAlignments(_ line: String) -> [Table.Alignment]? {
        guard line.contains("-"), line.allSatisfy({ "|:- \t".contains($0) }), line.contains("|") else { return nil }
        let cells = tableCells(line)
        guard cells.allSatisfy({ $0.range(of: "^:?-+:?$", options: .regularExpression) != nil }) else { return nil }
        return cells.map { $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .trailing) : .leading }
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == "#" && level < 6 {
            level += 1
            idx = trimmed.index(after: idx)
        }
        guard level > 0, idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        var text = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        // Strip optional closing ###
        while text.hasSuffix("#") {
            let without = text.dropLast()
            if without.isEmpty || without.last == " " || without.last == "#" {
                text = String(without)
            } else {
                break
            }
        }
        text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    private static func parseListItem(_ line: String) -> (ordered: Bool, ordinal: Int, depth: Int, indent: Int, text: String)? {
        let indent = leadingSpaceCount(line)
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first else { return nil }

        // Unordered: -, *, + followed by space
        if first == "-" || first == "*" || first == "+" {
            let after = trimmed.index(after: trimmed.startIndex)
            guard after < trimmed.endIndex, trimmed[after] == " " || trimmed[after] == "\t" else { return nil }
            let text = String(trimmed[trimmed.index(after: after)...]).trimmingCharacters(in: .whitespaces)
            return (false, 0, min(4, indent / 2), indent, text)
        }

        // Ordered: digits + "." or ")" + space
        if first.isASCII && first.isNumber {
            var idx = trimmed.startIndex
            var digits = ""
            while idx < trimmed.endIndex && trimmed[idx].isASCII && trimmed[idx].isNumber && digits.count < 6 {
                digits.append(trimmed[idx])
                idx = trimmed.index(after: idx)
            }
            guard !digits.isEmpty, idx < trimmed.endIndex, (trimmed[idx] == "." || trimmed[idx] == ")") else { return nil }
            let afterPunct = trimmed.index(after: idx)
            guard afterPunct < trimmed.endIndex, trimmed[afterPunct] == " " || trimmed[afterPunct] == "\t" else { return nil }
            let text = String(trimmed[trimmed.index(after: afterPunct)...]).trimmingCharacters(in: .whitespaces)
            return (true, Int(digits) ?? 1, min(4, indent / 2), indent, text)
        }

        return nil
    }

    // MARK: - Inline Parser

    public static func parseInlines(_ input: String, prompt: Bool = false) -> [Inline] {
        var result: [Inline] = []
        var buffer = ""
        let chars = Array(input)
        let n = chars.count
        var i = 0

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            result.append(.text(buffer))
            buffer.removeAll(keepingCapacity: true)
        }

        while i < n {
            let ch = chars[i]

            // Backslash escape for ASCII punctuation
            if ch == "\\", i + 1 < n, isEscapable(chars[i + 1]) {
                if prompt { buffer.append(ch) }
                buffer.append(chars[i + 1])
                i += 2
                continue
            }

            // Inline code span: `...` or ``...``
            if ch == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let closeIdx = findClosingBackticks(chars, from: i + ticks, count: ticks) {
                    flushBuffer()
                    var code = String(chars[(i + ticks)..<closeIdx])
                    if code.count >= 2 && code.first == " " && code.last == " " && !code.allSatisfy({ $0 == " " }) {
                        code = String(code.dropFirst().dropLast())
                    }
                    result.append(.code(code))
                    i = closeIdx + ticks
                    continue
                }
                buffer.append(contentsOf: repeatElement("`", count: ticks))
                i += ticks
                continue
            }

            // Link: [label](destination)
            if ch == "[" {
                if let link = parseLink(chars, from: i) {
                    flushBuffer()
                    let label: [Inline] = prompt ? [.text(String(chars[i..<link.nextIndex]))] : parseInlines(link.label)
                    result.append(.link(label: label, destination: link.destination))
                    i = link.nextIndex
                    continue
                }
            }

            // Bold+Italic ***...***
            if ch == "*", i + 2 < n, chars[i + 1] == "*", chars[i + 2] == "*" {
                if let closeIdx = findClosingDelimiter(chars, from: i + 3, delimiter: "***") {
                    let inner = String(chars[(i + 3)..<closeIdx])
                    if !inner.isEmpty {
                        flushBuffer()
                        result.append(.strong([.emphasis(parseInlines(inner, prompt: prompt))]))
                        i = closeIdx + 3
                        continue
                    }
                }
            }

            // Strong **...** or __...__
            if (ch == "*" || ch == "_"), i + 1 < n, chars[i + 1] == ch {
                let isUnderscore = ch == "_"
                let prevIsWord = i > 0 && isWordChar(chars[i - 1])
                if !isUnderscore || !prevIsWord {
                    let delim = isUnderscore ? "__" : "**"
                    if let closeIdx = findClosingDelimiter(chars, from: i + 2, delimiter: delim, requireWordBoundary: isUnderscore) {
                        let inner = String(chars[(i + 2)..<closeIdx])
                        if !inner.isEmpty && !inner.hasPrefix(" ") && !inner.hasSuffix(" ") {
                            flushBuffer()
                            result.append(.strong(parseInlines(inner, prompt: prompt)))
                            i = closeIdx + 2
                            continue
                        }
                    }
                }
            }

            // Strikethrough ~~...~~
            if !prompt, ch == "~", i + 1 < n, chars[i + 1] == "~" {
                if let closeIdx = findClosingDelimiter(chars, from: i + 2, delimiter: "~~") {
                    let inner = String(chars[(i + 2)..<closeIdx])
                    if !inner.isEmpty && !inner.hasPrefix(" ") && !inner.hasSuffix(" ") {
                        flushBuffer()
                        result.append(.strikethrough(parseInlines(inner, prompt: prompt)))
                        i = closeIdx + 2
                        continue
                    }
                }
            }

            // Emphasis *...* or _..._
            if ch == "*" || ch == "_" {
                let isUnderscore = ch == "_"
                let prevIsWord = i > 0 && isWordChar(chars[i - 1])
                if (!isUnderscore || !prevIsWord), i + 1 < n, chars[i + 1] != " ", chars[i + 1] != "\n", chars[i + 1] != ch {
                    if let closeIdx = findClosingSingleEmphasis(chars, from: i + 1, marker: ch, requireWordBoundary: isUnderscore) {
                        let inner = String(chars[(i + 1)..<closeIdx])
                        if !inner.isEmpty && !inner.hasSuffix(" ") {
                            flushBuffer()
                            result.append(.emphasis(parseInlines(inner, prompt: prompt)))
                            i = closeIdx + 1
                            continue
                        }
                    }
                }
            }

            // Autolink: https://..., http://..., ymux://..., obsidian://...
            if (ch == "h" || ch == "y" || ch == "o"),
               (i == 0 || chars[i - 1].isWhitespace || chars[i - 1] == "(" || chars[i - 1] == "["),
               let urlMatch = matchAutolink(chars, from: i) {
                flushBuffer()
                result.append(.link(label: [.text(urlMatch.url)], destination: urlMatch.url))
                i = urlMatch.nextIndex
                continue
            }

            buffer.append(ch)
            i += 1
        }

        flushBuffer()
        return result
    }

    private static func isEscapable(_ c: Character) -> Bool {
        "\\`*_{}[]()#+-.!~|<>".contains(c)
    }

    private static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber
    }

    private static func findClosingBackticks(_ chars: [Character], from start: Int, count: Int) -> Int? {
        var i = start
        let n = chars.count
        while i < n {
            if chars[i] == "`" {
                var run = 0
                while i + run < n && chars[i + run] == "`" { run += 1 }
                if run == count { return i }
                i += run
            } else {
                i += 1
            }
        }
        return nil
    }

    private static func findClosingDelimiter(
        _ chars: [Character],
        from start: Int,
        delimiter: String,
        requireWordBoundary: Bool = false
    ) -> Int? {
        let d = Array(delimiter)
        let dl = d.count
        let n = chars.count
        var i = start
        while i + dl <= n {
            if chars[i] == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let close = findClosingBackticks(chars, from: i + ticks, count: ticks) {
                    i = close + ticks
                    continue
                }
            }
            var matched = true
            for k in 0..<dl where chars[i + k] != d[k] {
                matched = false
                break
            }
            if matched {
                if requireWordBoundary && i + dl < n && isWordChar(chars[i + dl]) {
                    i += dl
                    continue
                }
                return i
            }
            i += 1
        }
        return nil
    }

    private static func findClosingSingleEmphasis(
        _ chars: [Character],
        from start: Int,
        marker: Character,
        requireWordBoundary: Bool
    ) -> Int? {
        var i = start
        let n = chars.count
        while i < n {
            if chars[i] == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if chars[i] == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let close = findClosingBackticks(chars, from: i + ticks, count: ticks) {
                    i = close + ticks
                    continue
                }
            }
            if chars[i] == marker {
                if i + 1 < n && chars[i + 1] == marker {
                    // Skip double delimiter inside single emphasis
                    i += 2
                    continue
                }
                if requireWordBoundary && i + 1 < n && isWordChar(chars[i + 1]) {
                    i += 1
                    continue
                }
                if i > start && chars[i - 1] != " " && chars[i - 1] != "\n" {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    private static func parseLink(_ chars: [Character], from start: Int) -> (label: String, destination: String, nextIndex: Int)? {
        let n = chars.count
        var i = start + 1
        var bracketDepth = 1
        while i < n && bracketDepth > 0 {
            if chars[i] == "\\" && i + 1 < n { i += 2; continue }
            if chars[i] == "[" { bracketDepth += 1 }
            else if chars[i] == "]" { bracketDepth -= 1; if bracketDepth == 0 { break } }
            else if chars[i] == "\n" { return nil }
            i += 1
        }
        guard bracketDepth == 0, i + 1 < n, chars[i + 1] == "(" else { return nil }
        let label = String(chars[(start + 1)..<i])
        var j = i + 2
        var parenDepth = 1
        while j < n && parenDepth > 0 {
            if chars[j] == "\\" && j + 1 < n { j += 2; continue }
            if chars[j] == "(" { parenDepth += 1 }
            else if chars[j] == ")" { parenDepth -= 1; if parenDepth == 0 { break } }
            else if chars[j].isWhitespace { return nil }
            j += 1
        }
        guard parenDepth == 0 else { return nil }
        let dest = String(chars[(i + 2)..<j])
        guard !dest.isEmpty else { return nil }
        return (label, dest, j + 1)
    }

    private static func matchAutolink(_ chars: [Character], from start: Int) -> (url: String, nextIndex: Int)? {
        let prefixes = ["https://", "http://", "ymux://", "obsidian://"]
        let remaining = chars.count - start
        var matchedPrefix: String?
        for prefix in prefixes where remaining > prefix.count {
            if String(chars[start..<(start + prefix.count)]).lowercased() == prefix {
                matchedPrefix = prefix
                break
            }
        }
        guard matchedPrefix != nil else { return nil }
        var end = start
        while end < chars.count && !chars[end].isWhitespace && chars[end] != "<" && chars[end] != ">" && chars[end] != "\"" {
            end += 1
        }
        while end > start {
            let last = chars[end - 1]
            if ".,;:!?)']。，；：！？".contains(last) {
                end -= 1
            } else {
                break
            }
        }
        guard end > start + (matchedPrefix?.count ?? 0) else { return nil }
        return (String(chars[start..<end]), end)
    }
}

extension FeedMarkdown {
    /// Both variants are parsed on the feed builder. Selection, filtering and
    /// window resizing never need to parse source on the UI thread.
    public struct Prompt: Sendable {
        public let full: [Segment]
        public let preview: [Segment]?
        public let remaining: Int
        public let limitLines: Bool
        private let hidden: String

        public func foldedPortionMatches(_ query: String) -> Bool {
            !query.isEmpty && hidden.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }

        public init(_ source: String) {
            let lines = source.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var segments: [Segment] = [], blocks: [Block] = []
            var units = 0, count = 0, kept = 0, cut = 0, firstTooLong = false
            var prefix: [Segment] = []
            var index = 0, blank = false
            func inlines(_ text: String) -> [Inline] { parseInlines(text, prompt: true) }
            func flush() {
                if !blocks.isEmpty { segments.append(.prose(blocks)); blocks = [] }
            }
            func add(_ block: Block) {
                if blank && !blocks.isEmpty { blocks.append(.promptGap) }
                blocks.append(block)
            }
            while index < lines.count {
                let start = index, line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                index += 1
                if trimmed.isEmpty { blank = true; continue }
                if let fence = parseOpeningFence(line) {
                    flush()
                    while index < lines.count && !isClosingFence(lines[index], char: fence.char, minLength: fence.length) {
                        index += 1
                    }
                    // Keep the entire info string. No generated language or copy label in the band.
                    let body = lines[(start + 1)..<index].joined(separator: "\n")
                    let code = fence.language.isEmpty ? body : fence.language + "\n" + body
                    segments.append(.codeBlock(language: nil, code: code))
                    if index < lines.count { index += 1 }
                } else if trimmed == "---" {
                    add(.thematicBreak)
                } else if let heading = parseHeading(trimmed) {
                    add(.heading(level: heading.level, inlines: inlines(heading.text)))
                } else if let item = parseListItem(line) {
                    let original = String(trimmed.prefix { !$0.isWhitespace })
                    let marker = original == "-" ? "•" : original
                    add(.promptList(marker: marker, depth: item.depth, inlines: inlines(item.text)))
                } else if trimmed.hasPrefix("> ") {
                    add(.blockquote(inlines(String(trimmed.dropFirst(2)))))
                } else if let table = promptTable(lines, at: start) {
                    add(.table(table))
                    index += table.rows.count + 1
                } else {
                    // Adjacent source lines form one paragraph. Keep every line
                    // break, with no Markdown processing inside structural JSON.
                    var content: [Inline] = []
                    var closing: String?
                    index = start
                    while index < lines.count {
                        let next = lines[index], text = next.trimmingCharacters(in: .whitespaces)
                        if index > start && closing == nil && (text.isEmpty || text == "---" || text.hasPrefix("> ") ||
                            parseHeading(text) != nil || parseListItem(next) != nil || parseOpeningFence(next) != nil ||
                            (next.contains("|") && index + 1 < lines.count && tableAlignments(lines[index + 1]) != nil)) { break }
                        if index > start { content.append(.text("\n")) }
                        if let end = closing, text != end {
                            content.append(.text(next))
                        } else if let tag = promptTag(text) {
                            content.append(.promptTag(next))
                            if closing != nil { closing = nil }
                            else if ["unseen_entries", "send_user_message_question_reply"].contains(tag) {
                                closing = "</\(tag)>"
                            }
                        } else {
                            content += inlines(next)
                        }
                        index += 1
                    }
                    add(.paragraph(content))
                }
                blank = false
                for row in lines[start..<index] { units += row.unicodeScalars.reduce(0) { $0 + displayWidth($1) } }
                count += 1
                if count == 1 { firstTooLong = units > 800 }
                if count == 1 || (count <= 8 && units <= 800) {
                    kept = count
                    cut = index
                    prefix = segments
                    if !blocks.isEmpty { prefix.append(.prose(blocks)) }
                }
            }
            flush()
            full = segments
            guard units > 1600 || count > 16 else {
                preview = nil; remaining = 0; limitLines = false; hidden = ""
                return
            }
            remaining = count - kept
            limitLines = firstTooLong
            // Never reparse partial source (it could end inside a tag or code span).
            // A hit anywhere in a line-limited block may be below the eighth wrapped line.
            hidden = firstTooLong ? source : lines.dropFirst(cut).joined(separator: "\n")
            preview = firstTooLong ? Self.limited(prefix) : prefix
        }

        /// Limiting TextKit to eight lines still shapes a whole paragraph.
        /// Bound the parsed prefix as well, keeping tag and link attributes intact.
        private static func limited(_ first: [Segment]) -> [Segment] {
            var budget = 800
            func take(_ text: String) -> String {
                String(text.prefix { ch in
                    for scalar in ch.unicodeScalars { budget -= displayWidth(scalar) }
                    return budget >= 0
                })
            }
            func takeInlines(_ values: [Inline]) -> [Inline] {
                var result: [Inline] = []
                for value in values {
                    guard budget > 0 else { break }
                    switch value {
                    case .text(let s): result.append(.text(take(s)))
                    case .code(let s): result.append(.code(take(s)))
                    case .promptTag(let s): result.append(.promptTag(take(s)))
                    case .strong(let children): result.append(.strong(takeInlines(children)))
                    case .emphasis(let children): result.append(.emphasis(takeInlines(children)))
                    case .strikethrough(let children): result.append(.strikethrough(takeInlines(children)))
                    case .link(let label, let url): result.append(.link(label: takeInlines(label), destination: url))
                    }
                }
                return result
            }
            switch first.first {
            case .codeBlock(let language, let code):
                return [.codeBlock(language: language, code: take(code).split(separator: "\n", omittingEmptySubsequences: false).prefix(8).joined(separator: "\n"))]
            case .prose(let blocks):
                guard let block = blocks.first else { return [] }
                let clipped: Block
                switch block {
                case .paragraph(let body): clipped = .paragraph(takeInlines(body))
                case .heading(let level, let body): clipped = .heading(level: level, inlines: takeInlines(body))
                case .blockquote(let body): clipped = .blockquote(takeInlines(body))
                case .promptList(let marker, let depth, let body):
                    clipped = .promptList(marker: marker, depth: depth, inlines: takeInlines(body))
                case .table(var table):
                    table.header = table.header.map(takeInlines)
                    var rows: [[[Inline]]] = []
                    for row in table.rows.prefix(7) where budget > 0 { rows.append(row.map(takeInlines)) }
                    table.rows = rows
                    clipped = .table(table)
                default: clipped = block
                }
                return [.prose([clipped])]
            case nil: return []
            }
        }
    }

    private static func displayWidth(_ scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0x1100...0x115f, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19,
             0xfe30...0xfe6f, 0xff01...0xff60, 0xffe0...0xffe6, 0x1f300...0x1faff, 0x20000...0x3fffd: return 2
        default: return 1
        }
    }

    // A single known tag, allowing quoted attributes to contain angle brackets.
    private static let tagPattern = try! NSRegularExpression(
        pattern: #"^<(/?(?:"# + PromptText.tags.joined(separator: "|") + #"))(?:\s(?:[^<>"']|"[^"]*"|'[^']*')*)?/?>$"#
    )
    static func promptTag(_ line: String) -> String? {
        guard line.first == "<", line.last == ">",
              let match = tagPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (line as NSString).substring(with: match.range(at: 1))
    }

    private static func promptTable(_ lines: [String], at start: Int) -> Table? {
        guard start + 1 < lines.count, lines[start].contains("|"), promptTag(lines[start].trimmingCharacters(in: .whitespaces)) == nil,
              let alignments = tableAlignments(lines[start + 1]) else { return nil }
        func row(_ line: String) -> [[Inline]] {
            tableCells(line, prompt: true).map { parseInlines($0, prompt: true) }
        }
        let header = row(lines[start])
        guard header.count == alignments.count else { return nil }
        var table = Table(alignments: alignments, header: header, rows: [])
        for line in lines.dropFirst(start + 2) {
            guard line.contains("|"), promptTag(line.trimmingCharacters(in: .whitespaces)) == nil else { break }
            let cells = row(line)
            guard cells.count == header.count else { break } // never discard extra cells
            table.rows.append(cells)
        }
        return table
    }
}
