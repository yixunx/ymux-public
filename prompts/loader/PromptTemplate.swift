import Foundation

/// A prompt file's text and markers, which are all between `{%` and `%}`:
///
///     {%# a note, not sent %}
///     {%= name %}                                  a placeholder
///     {% if name %} … {% else %} … {% endif %}     also `if not name`
///     {% include shared/file name="text" %}        another file, with a value of its own
///
/// Everything else is sent as it is. A note, `if`, `else` or `endif` alone on its line takes the
/// line with it, and the newline a file ends with isn't part of its text. What a placeholder puts
/// in (a user's routing instructions, say) is never read for markers.
public struct PromptTemplate: Sendable {
    public struct Mistake: Error, Equatable, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }
    indirect enum Node: Sendable, Equatable {
        case text(String), value(String)
        case condition(String, negated: Bool, then: [Node], otherwise: [Node])
        case include(String, [String: String])
    }
    let nodes: [Node]

    public init(_ source: String) throws(Mistake) {
        var rest = Substring(source), atLineStart = true
        // The innermost open `if` is last; the file itself is first.
        var open: [(name: String, negated: Bool, then: [Node]?, nodes: [Node])] = [("", false, nil, [])]
        func add(_ node: Node) { open[open.count - 1].nodes.append(node) }
        while let start = rest.range(of: "{%") {
            let before = rest[..<start.lowerBound]
            if !before.isEmpty { add(.text(String(before))); atLineStart = before.utf8.last == UInt8(ascii: "\n") }
            guard let end = rest[start.upperBound...].range(of: "%}") else { throw Mistake("{% without %}: \(rest[start.lowerBound...].prefix(60))") }
            let marker = rest[start.upperBound..<end.lowerBound]
            rest = rest[end.upperBound...]
            let words = marker.split(whereSeparator: \.isWhitespace).map(String.init)
            var takesLine = true
            if marker.hasPrefix("#") {
                // A note.
            } else if marker.hasPrefix("=") {
                let name = marker.dropFirst().trimmingCharacters(in: .whitespaces)
                guard Self.isName(name) else { throw Mistake("not a placeholder: {%\(marker)%}") }
                add(.value(name)); takesLine = false
            } else if words.first == "if", words.count == 2 || words.count == 3 && words[1] == "not", let name = words.last, Self.isName(name) {
                open.append((name, words.count == 3, nil, []))
            } else if words == ["else"], open.count > 1, open[open.count - 1].then == nil {
                open[open.count - 1].then = open[open.count - 1].nodes; open[open.count - 1].nodes = []
            } else if words == ["endif"], open.count > 1 {
                let closed = open.removeLast()
                add(.condition(closed.name, negated: closed.negated, then: closed.then ?? closed.nodes, otherwise: closed.then == nil ? [] : closed.nodes))
            } else if words.first == "include", words.count > 1 {
                add(.include(words[1], try Self.values(marker, after: words[1]))); takesLine = false
            } else { throw Mistake("unknown or misplaced marker: {%\(marker)%}") }
            if takesLine, atLineStart, rest.isEmpty || rest.utf8.first == UInt8(ascii: "\n") { rest = Substring(rest.unicodeScalars.dropFirst()) } else { atLineStart = false }
        }
        guard open.count == 1 else { throw Mistake("{% if \(open[open.count - 1].name) %} without {% endif %}") }
        if !rest.isEmpty { add(.text(String(rest))) }
        nodes = open[0].nodes
    }

    private static func isName(_ text: String) -> Bool { !text.isEmpty && text.allSatisfy { $0 == "_" || $0.isASCII && $0.isLowercase } }
    /// An include's `name="text"` values.
    private static func values(_ marker: Substring, after file: String) throws(Mistake) -> [String: String] {
        guard let found = marker.range(of: file) else { return [:] }
        var values: [String: String] = [:], rest = marker[found.upperBound...].drop(while: \.isWhitespace)
        while !rest.isEmpty {
            let parts = rest.split(separator: "\"", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].last == "=", isName(String(parts[0].dropLast())) else { throw Mistake("an include's values are name=\"text\": {%\(marker)%}") }
            values[String(parts[0].dropLast())] = String(parts[1])
            rest = parts[2].drop(while: \.isWhitespace)
        }
        return values
    }

    /// Every name and included file here, in all branches: what a caller has to supply.
    public var names: Set<String> { Self.collect(nodes) { if case .value(let name) = $0 { name } else if case .condition(let name, _, _, _) = $0 { name } else { nil } } }
    public var includes: Set<String> { Self.collect(nodes) { if case .include(let file, _) = $0 { file } else { nil } } }
    private static func collect(_ nodes: [Node], _ pick: (Node) -> String?) -> Set<String> {
        nodes.reduce(into: []) { found, node in
            if let name = pick(node) { found.insert(name) }
            if case .condition(_, _, let then, let otherwise) = node { found.formUnion(collect(then + otherwise, pick)) }
        }
    }

    /// The text for `values`. `file` finds an included file.
    public func text(_ values: [String: PromptValue], file: (String) throws -> PromptTemplate?) throws -> String {
        var text = try Self.render(nodes, values, file)
        if text.utf8.last == UInt8(ascii: "\n") { text.unicodeScalars.removeLast() }
        return text
    }
    private static func render(_ nodes: [Node], _ values: [String: PromptValue], _ file: (String) throws -> PromptTemplate?) throws -> String {
        var out = ""
        for node in nodes {
            switch node {
            case .text(let text): out += text
            case .value(let name):
                guard case .text(let text)? = values[name] else { throw Mistake("no text for {%= \(name) %}") }
                out += text
            case .condition(let name, let negated, let then, let otherwise):
                guard let value = values[name] else { throw Mistake("no value for {% if \(name) %}") }
                out += try render(value.isOn != negated ? then : otherwise, values, file)
            case .include(let name, let own):
                guard let template = try file(name) else { throw Mistake("no file \(name).md to include") }
                out += try template.text(values.merging(own.mapValues { .text($0) }) { $1 }, file: file)
            }
        }
        return out
    }
}
