import AppKit
import libxml2

/// Restores link destinations and Slack draft list markers using the plain clipboard text.
public enum PastedLinks {
    struct Link {
        var range: Range<Int>
        var href: String
    }

    public static func markdown(from board: NSPasteboard) -> String? {
        let custom = NSPasteboard.PasteboardType(SlackDraftPaste.clipboardType)
        guard let type = board.availableType(from: [.html, custom]), let plain = board.string(forType: .string) else { return nil }
        if type == .html {
            return board.string(forType: .html).flatMap { markdown(html: $0, plain: plain) }
        }
        return board.data(forType: custom).flatMap { SlackDraftPaste.markdown(customData: $0, plain: plain) }
    }

    /// nil leaves the editor's standard paste in charge, including when the flavors disagree.
    static func markdown(html: String, plain: String) -> String? {
        guard html.range(of: "<a", options: .caseInsensitive) != nil,
              let length = Int32(exactly: html.utf8.count) else { return nil }
        // Parsing, without a renderer, also keeps copied pages from loading images or scripts.
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NODEFDTD.rawValue
            | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        let document = html.withCString { htmlReadMemory($0, length, nil, "UTF-8", Int32(options)) }
        guard let document else { return nil }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document) else { return nil }

        var copy = HTMLCopy()
        copy.read(root)
        guard !copy.links.isEmpty, let indices = copy.align(to: plain) else { return nil }
        return replacingLinks(in: plain[...], indices: indices, links: copy.links)
    }

    static func replacingLinks(in plain: Substring, indices: [String.Index], links: [Link]) -> String? {
        var result = "", end = plain.startIndex
        for link in links {
            let start = indices[link.range.lowerBound]
            let next = plain.index(after: indices[link.range.upperBound - 1])
            let label = String(plain[start..<next])
            let href = link.href
            // Slack profile links, including @mentions, have the same rule as other links.
            guard label != href, withoutScheme(label) != withoutScheme(href),
                  let target = href.addingPercentEncoding(withAllowedCharacters: destinationCharacters) else { continue }
            // Backslash-brackets can be read as math in a discussion or review.
            let escaped = label.replacingOccurrences(of: #"\"#, with: #"\\"#)
                .replacingOccurrences(of: "[", with: "&#91;")
                .replacingOccurrences(of: "]", with: "&#93;")
            result += plain[end..<start] + "[\(escaped)](\(target))"
            end = next
        }
        return end == plain.startIndex ? nil : result + plain[end...]
    }

    private static let scheme = try! NSRegularExpression(pattern: #"^[a-zA-Z][a-zA-Z0-9+.-]*:(?://)?"#)
    private static func withoutScheme(_ text: String) -> String {
        scheme.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }
    // Percent-encoded parentheses also avoid ymux interpreting backslash-parentheses as math.
    private static let destinationCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        .union(CharacterSet(charactersIn: "()<>\\`")).inverted

    private struct HTMLCopy {
        var characters: [Character] = []
        var links: [Link] = []
        var listItems: Set<Int> = []

        mutating func read(_ node: xmlNodePtr) {
            let data = node.pointee
            if data.type == XML_TEXT_NODE, let content = data.content {
                characters.append(contentsOf: String(cString: content).filter { !$0.isWhitespace })
                return
            }
            guard data.type == XML_ELEMENT_NODE, let name = data.name else { return }
            let tag = String(cString: name)
            guard !["head", "script", "style", "template"].contains(tag), xmlHasProp(node, "hidden") == nil else { return }
            let start = characters.count
            if tag == "li" { listItems.insert(start) }
            var child = data.children
            while let current = child {
                read(current)
                child = current.pointee.next
            }
            if tag == "a", start < characters.count, let value = xmlGetProp(node, "href") {
                defer { xmlFree(value) }
                let href = String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !href.isEmpty { links.append(.init(range: start..<characters.count, href: href)) }
            }
        }

        /// Use the entire text as context so an unlinked occurrence of a repeated label
        /// cannot receive another occurrence's URL. List markers can be generated by copy.
        func align(to plain: String) -> [String.Index]? {
            let indices = plain.indices.filter { !plain[$0].isWhitespace }
            if indices.count == characters.count,
               zip(indices, characters).allSatisfy({ plain[$0] == $1 }) { return indices }
            guard !listItems.isEmpty else { return nil }
            let matches = Self.listMarker.matches(in: plain, range: NSRange(plain.startIndex..., in: plain))
            let markers = Dictionary(uniqueKeysWithValues: matches.compactMap { match in
                Range(match.range(at: 1), in: plain).map { ($0.lowerBound, $0.upperBound) }
            })
            var result: [String.Index] = [], position = 0
            for (offset, character) in characters.enumerated() {
                if listItems.contains(offset), position < indices.count, let limit = markers[indices[position]] {
                    while position < indices.count, indices[position] < limit { position += 1 }
                }
                guard position < indices.count, plain[indices[position]] == character else { return nil }
                result.append(indices[position])
                position += 1
            }
            return position == indices.count ? result : nil
        }

        private static let listMarker = try! NSRegularExpression(pattern: #"(?m)^[^\S\r\n]*([•◦▪‣⁃●*+-]|[0-9]+[.)])[^\S\r\n]+"#)
    }
}
