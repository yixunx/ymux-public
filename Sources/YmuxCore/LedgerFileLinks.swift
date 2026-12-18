import Foundation

extension LedgerMarkdown {
    /// Convert a linked host path into an Obsidian link or a file URL before saving it.
    public static func linkingLocalPaths(_ source: String) -> String {
        let output = NSMutableString(string: source)
        for link in fileLinkTargets(in: source).reversed() {
            guard let url = localPathURL(link.target) else { continue }
            output.replaceCharacters(in: link.range, with: url.absoluteString)
        }
        return output as String
    }

    /// The decoded spelling a file URL names. Keep traversal and symlink checks on
    /// the owning host, before Foundation can standardize the filesystem path.
    public static func fileLinkPath(_ url: URL) -> String? {
        guard url.isFileURL, GoalArtifact.validatedURL(url.absoluteString) != nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return parts.percentEncodedPath.removingPercentEncoding
    }

    /// File URL destinations in the same Markdown link syntax on both host platforms.
    static func linkedFilePaths(in source: String, home: String = NSHomeDirectory()) -> [String] {
        fileLinkTargets(in: source).compactMap { link in
            guard let url = linkURL(link.target) ?? localPathURL(link.target, home: home), let path = fileLinkPath(url) else { return nil }
            return normalizedFileLinkPath(path)
        }
    }

    static func normalizedFileLinkPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let parts = path.split(separator: "/")
        guard !parts.contains("..") else { return nil }
        let components = parts.filter { $0 != "." }
        guard !components.isEmpty else { return nil }
        return "/" + components.joined(separator: "/")
    }

    private static func localPathURL(_ target: String, home: String = NSHomeDirectory()) -> URL? {
        let expanded = target.hasPrefix("~/") ? home + String(target.dropFirst()) : target
        guard let path = normalizedFileLinkPath(expanded) else { return nil }
        // The authored path is normally literal. Also accept encoded Markdown paths.
        for spelling in [path, path.removingPercentEncoding].compactMap({ $0 }) {
            guard let path = normalizedFileLinkPath(spelling), let url = try? GoalArtifact.localFileURL(path) else { continue }
            // Keep Obsidian routing; otherwise keep the original components so a
            // daemon can refuse a symlink even if it existed when the link was saved.
            return url.isFileURL ? encodedFileLink(path) : url
        }
        return nil
    }

    /// Review text and older posts can still contain raw folder paths. Keep this
    /// fallback local to Markdown so it doesn't change URL validation or code links.
    static func markdownLinkURL(_ target: String) -> URL? {
        guard target.hasPrefix("/"), !target.hasPrefix("//") else { return linkURL(target) }
        guard let decoded = target.removingPercentEncoding, let path = normalizedFileLinkPath(decoded) else { return nil }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else { return nil }
        return encodedFileLink(path)
    }

    // These characters keep the generated destination literal inside Markdown.
    private static let markdownPathCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")

    private static func encodedFileLink(_ path: String) -> URL? {
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: markdownPathCharacters) else { return nil }
        var parts = URLComponents()
        parts.scheme = "file"; parts.host = ""; parts.percentEncodedPath = encoded
        return parts.url
    }

    /// Consume escapes, code, images and entire link tokens before looking at their
    /// targets. A substring resembling a link in a label, title or code is insufficient.
    private static let fileLinkToken = try! NSRegularExpression(pattern: #"""
        (?x)
          \\[[:punct:]]
        | (?<!\x60)(\x60+)(?!\x60)[\s\S]*?(?<!\x60)\1(?!\x60)
        | <!--[\s\S]*?(?:-->|$)
        | (!?)\[(?:\\[[:punct:]]|[^\[\]\\\n]|\[(?:\\[[:punct:]]|[^\[\]\\\n])*\])*\]\(
            [\t\x20]*(?:<([^<>\n]*)>|((?:\\[[:punct:]]|[^\s()<>\\]|\([^\s()<>\\]*\))*))
            (?:[\t\x20]+(?:"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|\((?:\\.|[^()\\\n])*\)))?[\t\x20]*\)
        | <((?i:file):[^<>\s]+)>
        | <(?:"[^"\n]*"|'[^'\n]*'|[^<>"'\n])*>
        | (\[|\])
        """#)
    private static let fileLinkComment = try! NSRegularExpression(pattern: #"<!--[\s\S]*?(?:-->|$)"#)
    private static let fenceLine = try! NSRegularExpression(pattern: #"^(?:[ \t]*>[ \t]?)*[ \t]*(?:(?:[-+*]|\d+[.)])[ \t]+)?(\x60{3,}|~{3,})(.*)$"#)

    private static func fileLinkTargets(in source: String) -> [(target: String, range: NSRange)] {
        let text = source as NSString
        let comments = fileLinkComment.matches(in: source, range: NSRange(location: 0, length: text.length)).map(\.range)
        var links: [(String, NSRange)] = []
        var fence: String?
        var start = 0
        func collect(to end: Int) {
            var bracketDepth = 0
            for match in fileLinkToken.matches(in: source, range: NSRange(location: start, length: end - start)) {
                let bracket = match.range(at: 6)
                if bracket.location != NSNotFound {
                    bracketDepth = max(0, bracketDepth + (text.substring(with: bracket) == "[" ? 1 : -1))
                    continue
                }
                guard bracketDepth == 0 else { continue }
                let ranges = (3...5).map { match.range(at: $0) }
                guard let target = ranges.first(where: { $0.location != NSNotFound }),
                      match.range(at: 2).length == 0 else { continue } // An image's target isn't a link.
                // Replace the angle brackets as well when converting a raw path.
                let replacement = target == ranges[0] ? NSRange(location: target.location - 1, length: target.length + 2) : target
                let destination = text.substring(with: target)
                // Markdown can reinterpret escapes and character references before
                // making a URL. Require a literal or percent-encoded spelling.
                guard !destination.contains("\\"),
                      destination.range(of: #"&(?:#[xX]?[0-9a-fA-F]+|[a-zA-Z][a-zA-Z0-9]*);"#, options: .regularExpression) == nil else { continue }
                links.append((destination, replacement))
            }
        }
        source.enumerateSubstrings(in: source.startIndex..<source.endIndex, options: [.byLines, .substringNotRequired]) { _, range, enclosing, _ in
            let line = NSRange(range, in: source)
            if fence == nil, comments.contains(where: { NSLocationInRange(line.location, $0) }) { return }
            let markerMatch = fenceLine.firstMatch(in: source, range: line)
            if let match = markerMatch {
                let marker = text.substring(with: match.range(at: 1))
                if let open = fence {
                    if marker.hasPrefix(open), text.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces).isEmpty {
                        fence = nil
                    }
                } else {
                    collect(to: line.location)
                    fence = marker
                }
            }
            if fence != nil || markerMatch != nil {
                start = NSMaxRange(NSRange(enclosing, in: source))
            }
        }
        if fence == nil { collect(to: text.length) }
        return links
    }
}
