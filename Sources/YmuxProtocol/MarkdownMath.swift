import Foundation

/// Finds the Markdown math that the Mac typesets and both clients keep out of emphasis parsing.
public enum MarkdownMath {
    /// One piece of math in a line: its range (UTF-16, delimiters included), its TeX and style.
    public struct Span: Equatable, Sendable {
        public var range: NSRange
        public var tex: String
        public var display: Bool
    }

    /// Math in one line of inline Markdown, outside code spans. Delimiters:
    /// - `\(…\)` inline and `\[…\]` display;
    /// - `$$…$$` display, with something other than spaces between them;
    /// - `$…$` inline, only when it reads as math rather than money or a shell variable: the
    ///   opening `$` starts the line or follows a space, opening punctuation (`(`, `[`, `{`, quotes),
    ///   Markdown emphasis or a non-ASCII character, and has no space after it; the closing `$`
    ///   has no space before it and no letter, digit, `{` or `$` after it; and no other `$` lies
    ///   between them. So "$5 and $10", "$HOME/$USER", "${A}${B}, and 100$" and "US$5" stay
    ///   text, while "$x^2$", "设$x$为", "**$x$**" and "($a+b$)" are math.
    /// `\$` is a literal dollar sign, and nothing crosses a line break or a code span.
    public static func spans(in line: String) -> [Span] {
        let text = Array(line.utf16), ns = line as NSString
        let code = codeSpan.matches(in: line, range: NSRange(location: 0, length: ns.length)).map(\.range)
        func at(_ i: Int) -> UInt16? { i >= 0 && i < text.count ? text[i] : nil }
        func inCode(_ range: NSRange) -> Bool { code.contains { NSIntersectionRange($0, range).length > 0 } }
        func tex(_ from: Int, _ to: Int) -> String { ns.substring(with: NSRange(location: from, length: to - from)) }
        func span(_ from: Int, _ to: Int, _ tex: String, _ display: Bool) -> Span? {
            let range = NSRange(location: from, length: to - from)
            guard !tex.trimmingCharacters(in: .whitespaces).isEmpty, !inCode(range) else { return nil }
            return Span(range: range, tex: tex, display: display)
        }
        var result: [Span] = [], i = 0
        while i < text.count {
            if let block = code.first(where: { $0.location == i }) { i = NSMaxRange(block); continue }
            let c = text[i]
            if c == backslash {
                let next = at(i + 1)
                if next == paren || next == bracket {
                    let display = next == bracket, close = display ? closeBracket : closeParen
                    // `\)`/`\]` ends it; other escapes (`\\`, `\{`) are part of the TeX.
                    var j = i + 2, end: Int?
                    while j < text.count, text[j] != newline {
                        if text[j] == backslash { if at(j + 1) == close { end = j; break }; j += 2 } else { j += 1 }
                    }
                    if let end, let span = span(i, end + 2, tex(i + 2, end), display) { result.append(span); i = end + 2; continue }
                }
                i += 2; continue
            }
            guard c == dollar else { i += 1; continue }
            if at(i + 1) == dollar {
                var j = i + 2, end: Int?
                while j + 1 < text.count, text[j] != newline {
                    if text[j] == backslash { j += 2; continue }
                    if text[j] == dollar, text[j + 1] == dollar { end = j; break }
                    j += 1
                }
                if let end, let span = span(i, end + 2, tex(i + 2, end), true) { result.append(span); i = end + 2; continue }
                i += 2; continue
            }
            if let next = at(i + 1), !isSpace(next), at(i - 1).map(opensMath) ?? true {
                var j = i + 1, end: Int?
                while j < text.count, text[j] != newline {
                    if text[j] == backslash { j += 2; continue }
                    if text[j] == dollar {
                        let after = at(j + 1)
                        if !isSpace(text[j - 1]), !(after.map { isASCIIAlphanumeric($0) || $0 == brace || $0 == dollar } ?? false) { end = j }
                        break
                    }
                    j += 1
                }
                if let end, let span = span(i, end + 1, tex(i + 1, end), false) { result.append(span); i = end + 1; continue }
            }
            i += 1
        }
        return result
    }

    /// A display block starting at `lines[start]`: `$$` or `\[` opening a line, the matching
    /// delimiter ending it or a later line, with no blank line in between (an unclosed opener
    /// doesn't swallow the paragraphs after it). Returns the TeX and the line after the block.
    public static func block(_ lines: [String], at start: Int) -> (tex: String, next: Int)? {
        let first = lines[start].trimmingCharacters(in: .whitespaces)
        let (open, close) = first.hasPrefix("$$") ? ("$$", "$$") : first.hasPrefix("\\[") ? ("\\[", "\\]") : ("", "")
        guard !open.isEmpty else { return nil }
        let rest = String(first.dropFirst(open.count))
        if rest.hasSuffix(close), !rest.isEmpty {
            // One line: `$$…$$` holding no other `$$` (else it's inline math, "$$a$$ and $$b$$").
            let tex = String(rest.dropLast(close.count))
            guard !tex.contains(close), !tex.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return (tex, start + 1)
        }
        guard !rest.contains(close) else { return nil }
        var body = [rest], i = start + 1
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return nil }
            if line.hasSuffix(close) {
                let last = String(line.dropLast(close.count))
                guard !last.contains(close) else { return nil }
                body.append(last)
                let tex = body.joined(separator: "\n")
                return tex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (tex, i + 1)
            }
            if line.contains(close) { return nil }
            body.append(lines[i]); i += 1
        }
        return nil
    }

    private static let codeSpan = try! NSRegularExpression(pattern: #"(`+)(.*?)\1"#)
    private static let backslash = UInt16(UInt8(ascii: "\\")), dollar = UInt16(UInt8(ascii: "$")), newline = UInt16(UInt8(ascii: "\n"))
    private static let paren = UInt16(UInt8(ascii: "(")), closeParen = UInt16(UInt8(ascii: ")"))
    private static let bracket = UInt16(UInt8(ascii: "[")), closeBracket = UInt16(UInt8(ascii: "]")), brace = UInt16(UInt8(ascii: "{"))
    private static func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0xA0 || c == 0x3000 }
    /// What may come just before an opening `$`: a space, opening punctuation, Markdown emphasis
    /// or anything outside ASCII (CJK text and its punctuation), not a letter, digit or `}`.
    private static func opensMath(_ c: UInt16) -> Bool { c > 0x7F || isSpace(c) || "([{\"'*_~".utf16.contains(c) }
    private static func isASCIIAlphanumeric(_ c: UInt16) -> Bool { (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) }
}
