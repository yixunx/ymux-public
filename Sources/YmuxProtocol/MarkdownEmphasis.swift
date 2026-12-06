#if canImport(Darwin)
import Foundation

/// Adapts CJK-adjacent emphasis to Foundation's CommonMark parser on macOS and iOS.
public enum MarkdownEmphasis {
    public static func parse(_ source: String, options: AttributedString.MarkdownParsingOptions) throws -> AttributedString {
        let edits = candidates(in: source)
        guard !edits.isEmpty else { return try AttributedString(markdown: source, options: options) }

        // Ask the parser which source ranges are prose. This handles nested links, references,
        // code spans, and code blocks with the same rules as the caller's Markdown mode.
        var positionedOptions = options
        positionedOptions.appliesSourcePositionAttributes = true
        var original = try AttributedString(markdown: source, options: positionedOptions)
        let prose = original.runs.compactMap { run -> Range<String.Index>? in
            guard run.link == nil, run.imageURL == nil,
                  run.inlinePresentationIntent?.contains(.code) != true,
                  run.presentationIntent?.components.contains(where: {
                      if case .codeBlock = $0.kind { return true }
                      return false
                  }) != true else { return nil }
            return run.markdownSourcePosition.flatMap { Range($0, in: source) }
        }

        let math = mathRanges(in: source)
        let insertions = edits.filter { edit in
            prose.contains { $0.contains(edit.left) } && prose.contains { $0.contains(edit.right) }
                && !math.contains { $0.contains(edit.insertion) }
        }
        // Pick a marker that isn't authored text, including a numeric reference decoded by Markdown.
        if !options.appliesSourcePositionAttributes { original.markdownSourcePosition = nil }
        guard !insertions.isEmpty, let sentinel = unusedSentinel(in: source, parsed: original) else { return original }

        var prepared = "", previous = source.startIndex
        for edit in insertions {
            prepared += source[previous..<edit.insertion]
            prepared.append(sentinel)
            previous = edit.insertion
        }
        prepared += source[previous...]

        let parsed = try AttributedString(markdown: prepared, options: options)
        let marker = String(sentinel)
        var result = AttributedString()
        for run in parsed.runs {
            let raw = String(parsed[run.range].characters)
            result.append(AttributedString(raw.replacingOccurrences(of: marker, with: "", options: .literal), attributes: run.attributes))
        }
        return result
    }

    private struct Edit {
        let left: String.Index
        let right: String.Index
        let insertion: String.Index
    }

    private static let delimiters = try! NSRegularExpression(pattern: #"\*+|~+"#)

    private static func candidates(in source: String) -> [Edit] {
        delimiters.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap { match in
            guard let marker = Range(match.range, in: source),
                  marker.lowerBound > source.startIndex, marker.upperBound < source.endIndex,
                  source[marker.lowerBound] == "*" || match.range.length == 2 else { return nil }
            let left = source.index(before: marker.lowerBound), right = marker.upperBound
            guard let leftIsPunctuation = cjkPunctuation(source[left]),
                  let rightIsPunctuation = cjkPunctuation(source[right]),
                  leftIsPunctuation != rightIsPunctuation else { return nil }
            return Edit(left: left, right: right, insertion: leftIsPunctuation ? marker.lowerBound : right)
        }
    }

    // CJK-friendly amendment, §2.1: wide, fullwidth or halfwidth (EAW W/F/H), or
    // Hangul script. Run ICU's Unicode properties through Foundation on both platforms.
    private static let cjk = try! NSRegularExpression(pattern: #"\A[\p{ea=W}\p{ea=F}\p{ea=H}\p{sc=Hangul}]\z"#)
    private static let punctuation = CharacterSet.punctuationCharacters.union(.symbols)

    /// nil for a non-CJK character, true for CommonMark punctuation (Unicode P or S).
    private static func cjkPunctuation(_ character: Character) -> Bool? {
        guard !character.isWhitespace, let base = character.unicodeScalars.first,
              !base.properties.isEmojiPresentation, !character.unicodeScalars.contains("\u{FE0F}") else { return nil }
        switch character {
        case "‘\u{FE01}", "’\u{FE01}", "“\u{FE01}", "”\u{FE01}": return true
        default: break
        }
        let scalar = String(base)
        guard cjk.firstMatch(in: scalar, range: NSRange(location: 0, length: scalar.utf16.count)) != nil else { return nil }
        return punctuation.contains(base)
    }

    private static func unusedSentinel(in source: String, parsed: AttributedString) -> Character? {
        let rendered = String(parsed.characters)
        let first: Unicode.Scalar = "\u{E010}"
        guard source.unicodeScalars.contains(first) || rendered.unicodeScalars.contains(first) else {
            return Character(first)
        }
        let used = Set(source.unicodeScalars).union(rendered.unicodeScalars)
        return (0xE011...0xF8FF).lazy.compactMap { Unicode.Scalar($0) }
            .first { !used.contains($0) }.map { Character($0) }
    }

    private static func mathRanges(in source: String) -> [Range<String.Index>] {
        guard source.contains("$") || source.contains("\\") else { return [] }
        let slices = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let lines = slices.map(String.init)
        var ranges: [Range<String.Index>] = [], index = 0
        while index < lines.count {
            let line = slices[index]
            if let block = MarkdownMath.block(lines, at: index) {
                ranges.append(line.startIndex..<slices[block.next - 1].endIndex)
                index = block.next
            } else {
                ranges += MarkdownMath.spans(in: lines[index]).compactMap { Range($0.range, in: line) }
                index += 1
            }
        }
        return ranges
    }
}
#endif
