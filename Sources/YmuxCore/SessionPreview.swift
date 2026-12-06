import Foundation

/// Display text for a session listing. This is deliberately lossy: inspect the
/// session to read the original text. Preview markup never identifies a delivery.
enum SessionPreview {
    private static let transportBlocks = try! NSRegularExpression(
        pattern: #"<(task-notification|ymux-application-context)>[\s\S]*?<\s*\\?/\s*\1\s*>"#,
        options: [.caseInsensitive])
    private static let taskSummary = try! NSRegularExpression(pattern: #"<summary>\s*([^<]+?)\s*</summary>"#)
    private static let sender = try! NSRegularExpression(pattern: #"\bfrom\s*=\s*"([^"\r\n]+)""#)
    private static let tags = PromptText.tags + ["agent-message", "task-notification"]
    private static let markers = try! NSRegularExpression(
        pattern: #"<\s*(\\?/)?\s*("# + tags.joined(separator: "|") + #")(?=[\s/>]|$)([^<>\r\n]*)(?:>|(?=[<>\r\n]|$))"#,
        options: [.caseInsensitive])

    static func text(_ original: String) -> String {
        var preview = original
        if preview.contains("<") {
            preview = replacing(transportBlocks, in: preview) { match, source in
                let isTask = source.substring(with: match.range(at: 1)).lowercased() == "task-notification"
                guard isTask else { return "application context" }
                let body = source.substring(with: match.range) as NSString
                guard let summary = taskSummary.firstMatch(in: body as String, range: NSRange(location: 0, length: body.length)) else {
                    return "task notification"
                }
                return "task notification: " + body.substring(with: summary.range(at: 1))
            }
            preview = replacing(markers, in: preview) { match, source in
                guard match.range(at: 1).location == NSNotFound else { return "" }
                let name = source.substring(with: match.range(at: 2)).lowercased()
                if name == "agent-message" {
                    if let attribute = sender.firstMatch(in: source as String, range: match.range(at: 3)) {
                        return "message from " + source.substring(with: attribute.range(at: 1)) + ": "
                    }
                    return "agent message: "
                }
                if name == "ymux-application-context" { return "application context: " }
                return name.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ") + ": "
            }
        }
        if preview != original { preview = preview.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return preview.count > 300 ? String(preview.prefix(300)) + "…" : preview
    }

    private static func replacing(_ pattern: NSRegularExpression, in text: String, with replacement: (NSTextCheckingResult, NSString) -> String) -> String {
        let source = text as NSString
        let matches = pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var offset = 0
        for match in matches {
            result += source.substring(with: NSRange(location: offset, length: match.range.location - offset))
            result += replacement(match, source)
            offset = NSMaxRange(match.range)
        }
        return result + source.substring(from: offset)
    }
}
