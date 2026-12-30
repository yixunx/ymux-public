import Foundation
import YmuxProtocol

/// A dependency-free Markdown presentation for goal discussions. Raw HTML is
/// displayed as text; web, Obsidian and local file links and scoped image assets render.
public enum LedgerMarkdown {
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }
    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&amp;", with: "&")
    }
    public static func imageURL(_ source: String) -> URL? {
        if let url = GoalArtifact.validatedURL(source), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return url }
        guard source.hasPrefix("assets/"), !source.contains("\\"), !source.contains("%"),
              !source.split(separator: "/").contains(".."), !source.contains("?"), !source.contains("#") else { return nil }
        var parts = URLComponents(); parts.scheme = "ymux-asset"; parts.host = "image"; parts.path = "/" + source
        return parts.url
    }
    public static func attachmentURL(_ source: String) -> URL? {
        guard source.hasPrefix("assets/"), let image = imageURL(source) else { return nil }
        var parts = URLComponents(url: image, resolvingAgainstBaseURL: false)!
        parts.host = "file"
        return parts.url
    }
    public static func attachmentFile(_ url: URL, directory: URL) -> URL? {
        guard url.scheme == "ymux-asset", url.host == "file", url.query == nil, url.fragment == nil,
              let expected = attachmentURL(String(url.path.dropFirst())), expected == url else { return nil }
        let root = directory.appendingPathComponent("assets").standardizedFileURL
        let file = directory.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL
        guard root == root.resolvingSymlinksInPath(), file == file.resolvingSymlinksInPath(),
              file.path.hasPrefix(root.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return file
    }
    /// The pasted PNG a `ymux-asset://image/assets/…` request names, only inside
    /// `directory`'s assets folder, without symlinks or path traversal. The
    /// discussion's and the Review page's web views both serve images with it.
    public static func assetImageFile(_ url: URL, directory: URL) -> URL? {
        guard url.scheme == "ymux-asset", url.host == "image", url.path.hasPrefix("/assets/") else { return nil }
        let root = directory.appendingPathComponent("assets").resolvingSymlinksInPath().standardizedFileURL
        let file = directory.appendingPathComponent(String(url.path.dropFirst())).resolvingSymlinksInPath().standardizedFileURL
        guard root.path == directory.appendingPathComponent("assets").standardizedFileURL.path,
              file.path == directory.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL.path,
              file.path.hasPrefix(root.path + "/"), file.pathExtension.lowercased() == "png",
              let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 32 * 1024 * 1024 else { return nil }
        return file
    }
    private static let attachmentTarget = try! NSRegularExpression(pattern: #"!?\[[^\]\n]*\]\((assets/[^\s)]+)\)"#)
    /// The `assets/…` targets of the Markdown links and images in `text`, which
    /// is how pasted and attached files appear (#256), in order and once each.
    public static func attachmentTargets(in text: String) -> [String] {
        let ns = text as NSString
        var seen = Set<String>()
        return attachmentTarget.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }.filter { seen.insert($0).inserted }
    }
    /// The files `text` attaches that exist in `directory`'s assets folder, with their absolute paths.
    public static func attachmentPaths(in text: String, directory: URL?) -> [(target: String, path: String)] {
        guard let directory else { return [] }
        return attachmentTargets(in: text).compactMap { target in
            attachmentURL(target).flatMap { attachmentFile($0, directory: directory) }.map { (target, $0.path) }
        }
    }
    /// Discussion links may open a vault or note, including the documented path
    /// and shorthand forms. Mutation/callback parameters are not navigation.
    /// The guide a `ymux://review?guide=<id>` link opens in its goal's Review tab (#188).
    public static func reviewGuideID(_ url: URL) -> String? { HostAPI.reviewGuideID(url) }
    /// The discussion a `ymux://goal?id=<id>` link opens (#373).
    public static func goalID(_ url: URL) -> String? { GoalReference.goalID(url) }
    /// The trigger version a `ymux://trigger?id=<id>&version=<sha256>` link opens in the Triggers tab:
    /// a proposal's human action carries one.
    public static func triggerLink(_ url: URL) -> (id: String, version: String?)? {
        guard url.scheme?.lowercased() == "ymux", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.host?.lowercased() == "trigger",
              parts.path.isEmpty || parts.path == "/", parts.user == nil, parts.password == nil, parts.port == nil,
              let items = parts.queryItems, (1...2).contains(items.count), Set(items.map(\.name)).isSubset(of: ["id", "version"]), Set(items.map(\.name)).count == items.count,
              let id = items.first(where: { $0.name == "id" })?.value, id.range(of: "^[a-z0-9][a-z0-9._-]{1,63}$", options: .regularExpression) != nil else { return nil }
        let version = items.first { $0.name == "version" }?.value
        if let version { guard version.count == 64, version.allSatisfy(\.isHexDigit) else { return nil } }
        return (id, version)
    }
    private static let reviewLinkPattern = try! NSRegularExpression(pattern: #"(?i)ymux://review/?\?guide=[a-z0-9-]{1,64}(?![a-z0-9=&-])"#)

    /// The guides a line of Markdown links to with `ymux://review?guide=<id>`.
    static func reviewGuideIDs(in text: String) -> Set<String> {
        let links = reviewLinkPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return Set(links.compactMap { match in
            Range(match.range, in: text).flatMap { URL(string: String(text[$0])) }.flatMap(reviewGuideID)
        })
    }
    public static func linkURL(_ text: String) -> URL? {
        guard !text.isEmpty, text.count <= 4096,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(string: text), let url = parts.url,
              parts.user == nil, parts.password == nil else { return nil }
        if parts.scheme?.lowercased() == "ymux" { return reviewGuideID(url) != nil || goalID(url) != nil || triggerLink(url) != nil ? url : nil }
        guard parts.scheme?.lowercased() == "obsidian" else { return GoalArtifact.validatedURL(text) }
        guard parts.port == nil else { return nil }
        let items = parts.queryItems ?? []
        guard Set(items.map(\.name)).count == items.count,
              items.allSatisfy({ $0.value?.isEmpty == false && !$0.value!.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) else { return nil }
        switch parts.host?.lowercased() ?? "" {
        case "open":
            guard parts.path.isEmpty, Set(items.map(\.name)).isSubset(of: ["vault", "file", "path", "paneType"]) else { return nil }
            let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
            if let pane = values["paneType"], !["tab", "split", "window"].contains(pane) { return nil }
            if let path = values["path"] { guard path.hasPrefix("/"), path != "/" else { return nil } }
            else { guard values["vault"] != nil else { return nil } }
        case "vault":
            guard items.isEmpty, !parts.path.split(separator: "/").isEmpty else { return nil }
        case "":
            guard items.isEmpty, parts.path.hasPrefix("/"), parts.path != "/" else { return nil }
        default: return nil
        }
        return url
    }
    /// WebKit drops a click on a `file:` link in a page with no file origin before
    /// the navigation delegate hears of it (#242), so pages carry these links under
    /// their own scheme and the click comes back through `clickedLink`.
    private static let pageFileScheme = "ymux-file"
    private static func pageHref(_ url: URL) -> String {
        url.isFileURL ? pageFileScheme + url.absoluteString.dropFirst("file".count) : url.absoluteString
    }
    /// The validated link behind a click in a page, as `linkURL` returns it.
    public static func clickedLink(_ url: URL) -> URL? {
        let text = url.absoluteString
        return linkURL(url.scheme == pageFileScheme ? "file" + text.dropFirst(pageFileScheme.count) : text)
    }
    /// Full-width and CJK punctuation (`，`, `。`, `）`, `“`…) ends a bare link: in
    /// Chinese or Japanese text it follows a URL without a space (#164).
    private static func endsBareLink(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            (0x3000...0x303F).contains($0.value) || (0xFF00...0xFF0F).contains($0.value) || (0xFF1A...0xFF20).contains($0.value)
                || (0xFF3B...0xFF40).contains($0.value) || (0xFF5B...0xFF65).contains($0.value) || (0x2018...0x201F).contains($0.value) || [0x2026, 0x2014].contains($0.value)
        }
    }
    /// A goal link pasted without Markdown (#478) counts too.
    private static let bareURL = try! NSRegularExpression(pattern: #"(?:obsidian|https?)://[^\s<>"`]+|\#(GoalReference.pattern)(?![a-z0-9=&_-])"#, options: .caseInsensitive)
    private static let autolinkProtected: [NSRegularExpression] = {
        // CommonMark recommends supporting at least three levels of balanced parentheses in a destination.
        let labelText = #"\\.|[^\[\]\\\r\n]"#
        let targetText = #"\\.|[^()\\\r\n]"#
        let label = (0..<3).reduce("(?:\(labelText))") { nested, _ in
            #"(?:\#(labelText)|\[\#(nested)*\])"#
        }
        let target = (0..<3).reduce("(?:\(targetText))") { nested, _ in
            #"(?:\#(targetText)|\(\#(nested)*\))"#
        }
        return [#"(`+)(.*?)\1"#, #"!?(?:\[\#(label)*\])\(\#(target)*\)"#, #"<[^>\n]+>"#]
            .map { try! NSRegularExpression(pattern: $0) }
    }()
    /// Bare web and Obsidian links become `<…>` autolinks before Markdown runs, so
    /// URI punctuation isn't read as emphasis and trailing punctuation stays text.
    /// Existing links, images and code spans keep their authored meaning.
    private static func autolinkBareURLs(_ source: String) -> String {
        let ns = source as NSString, range = NSRange(location: 0, length: ns.length)
        let matches = bareURL.matches(in: source, range: range)
        guard !matches.isEmpty else { return source }
        let protected = autolinkProtected.flatMap { $0.matches(in: source, range: range).map(\.range) }
        let output = NSMutableString(string: source)
        for match in matches.reversed() {
            guard !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            var value = ns.substring(with: match.range)
            if let end = value.firstIndex(where: endsBareLink) { value = String(value[..<end]) }
            let prefix = ns.substring(to: match.range.location)
            var previous = ""
            while previous != value {
                previous = value
                while let last = value.last, ".,;:!?".contains(last) { value.removeLast() }
                for (open, close) in [("(", ")"), ("[", "]"), ("{", "}")] {
                    while value.hasSuffix(close), value.filter({ String($0) == close }).count > value.filter({ String($0) == open }).count { value.removeLast() }
                }
                for marker in ["**", "__", "~~", "*", "_"] where prefix.hasSuffix(marker) && value.hasSuffix(marker) { value.removeLast(marker.count) }
            }
            guard linkURL(value) != nil else { continue }
            output.replaceCharacters(in: NSRange(location: match.range.location, length: (value as NSString).length), with: "<" + value + ">")
        }
        return output as String
    }
    public static func inline(_ source: String) -> String {
        // Math (#317) is set aside before Markdown runs, which would read `\(` as an escaped
        // parenthesis and `_` or `*` in TeX as emphasis, and put back as the renderer's HTML.
        guard let math = LedgerMath.current else { return inlineMarkdown(source) }
        let spans = LedgerMath.spans(in: source)
        guard !spans.isEmpty else { return inlineMarkdown(source) }
        let ns = source as NSString, marked = NSMutableString(string: source)
        for (index, span) in spans.enumerated().reversed() { marked.replaceCharacters(in: span.range, with: mathMark(index)) }
        var html = inlineMarkdown(marked as String)
        for (index, span) in spans.enumerated() {
            html = html.replacingOccurrences(of: mathMark(index), with: math.render(span.tex, span.display) ?? escape(ns.substring(with: span.range)))
        }
        return html
    }
    /// Stands for a piece of math while Markdown runs: private-use characters, which no Markdown
    /// syntax uses or escapes, around its index.
    private static func mathMark(_ index: Int) -> String { "\u{E000}\(index)\u{E001}" }
    private static func inlineMarkdown(_ source: String) -> String {
        let expression = try! NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^\s)]+)\)"#)
        let ns = source as NSString
        let code = try! NSRegularExpression(pattern: #"(`+)(.*?)\1"#)
        let codeRanges = code.matches(in: source, range: NSRange(location: 0, length: ns.length)).map(\.range)
        var html = "", end = 0
        for match in expression.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            if codeRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) { continue }
            html += inlineText(ns.substring(with: NSRange(location: end, length: match.range.location - end)))
            let alt = ns.substring(with: match.range(at: 1)), target = ns.substring(with: match.range(at: 2))
            if let media = codeLinks?.media { html += media(target, alt) }
            else if let url = imageURL(target) { html += "<img loading=\"lazy\" src=\"\(escape(url.absoluteString))\" alt=\"\(escape(alt))\">" }
            else { html += escape(ns.substring(with: match.range)) }
            end = NSMaxRange(match.range)
        }
        return html + inlineText(ns.substring(from: end))
    }
    /// Links to code while a Review page renders (#188 round 4): `link` maps a
    /// Markdown link's target and `code` a code span's text to a page link, or
    /// nil to leave them as they are.
    public struct CodeLinks: @unchecked Sendable {
        public var link: (String) -> String?
        public var code: (String) -> String?
        /// An image reference's HTML (target, alt), in place of the usual `<img>`.
        public var media: ((String, String) -> String)?
        public init(link: @escaping (String) -> String?, code: @escaping (String) -> String?, media: ((String, String) -> String)? = nil) { self.link = link; self.code = code; self.media = media }
    }
    @TaskLocal public static var codeLinks: CodeLinks?
    private static func inlineText(_ source: String) -> String {
        #if !canImport(Darwin)
        // LINUX: Foundation there has no Markdown parser, so inline Markdown shows as written,
        // as it does on macOS when parsing fails.
        return escape(source)
        #else
        guard let attributed = try? MarkdownEmphasis.parse(autolinkBareURLs(source), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return escape(source) }
        let code = codeLinks
        func styled(_ text: String, _ intent: InlinePresentationIntent) -> String {
            var text = text
            if intent.contains(.stronglyEmphasized) { text = "<strong>" + text + "</strong>" }
            if intent.contains(.emphasized) { text = "<em>" + text + "</em>" }
            if intent.contains(.strikethrough) { text = "<del>" + text + "</del>" }
            return text
        }
        func html(_ range: Range<AttributedString.Index>) -> String {
            attributed[range].runs.map { run in
                let raw = String(attributed[run.range].characters)
                var text = escape(raw).replacingOccurrences(of: "\n", with: "<br>")
                let intent = run.inlinePresentationIntent ?? []
                if intent.contains(.code) {
                    text = "<code>" + text + "</code>"
                    if run.link == nil, let href = code?.code(raw) { text = "<a class=\"codelink\" href=\"\(escape(href))\">" + text + "</a>" }
                }
                text = styled(text, intent)
                if let link = run.link, let href = code?.link(link.absoluteString.removingPercentEncoding ?? link.absoluteString) { text = "<a class=\"codelink\" href=\"\(escape(href))\">" + text + "</a>" }
                else if let link = run.link, GoalReference.goalID(link) == nil, let safe = attachmentURL(link.absoluteString.removingPercentEncoding ?? link.absoluteString) ?? markdownLinkURL(link.absoluteString) { text = "<a href=\"\(escape(pageHref(safe)))\">" + text + "</a>" }
                return text
            }.joined()
        }
        // Goal links and bare goal IDs (#478) are placeholders for what the page shows of the goal.
        var result = "", end = attributed.startIndex
        for mention in attributed.goalMentions where !mention.isCode || code?.code(mention.id) == nil {
            result += html(end..<mention.range.lowerBound)
            // The style all of it has goes around the chip; a link whose label is partly bold keeps that inside.
            let shared = attributed[mention.range].runs.reduce(nil as InlinePresentationIntent?) { all, run in all.map { $0.intersection(run.inlinePresentationIntent ?? []) } ?? run.inlinePresentationIntent ?? [] } ?? []
            let label = mention.label.map { (text: $0.replacingOccurrences(of: "\u{E000}\\d+\u{E001}", with: "…", options: .regularExpression), html: html(mention.range)) }
            result += styled(GoalMentionHTML.anchor(mention.id, entryID: mention.entryID, label: label, code: mention.isCode), shared)
            end = mention.range.upperBound
        }
        return result + html(end..<attributed.endIndex)
        #endif
    }
    /// One line of inline Markdown for native text, such as a human action (#187).
    /// Unrecognized destinations become plain text.
    public static func attributedInline(_ source: String) -> AttributedString {
        #if !canImport(Darwin)
        return AttributedString(source)  // LINUX: no Markdown parser; see `inlineText`
        #else
        guard var attributed = try? MarkdownEmphasis.parse(autolinkBareURLs(source), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return AttributedString(source) }
        for run in attributed.runs where run.link != nil {
            attributed[run.range].link = run.link.flatMap { markdownLinkURL($0.absoluteString) }
        }
        return attributed
        #endif
    }
    /// The words of an inline Markdown line without its syntax, for menus and tooltips.
    public static func plainInline(_ source: String) -> String { String(attributedInline(source).characters) }
    /// Every workspace update redraws the open discussion, including each streamed
    /// agent token, so unchanged messages reuse their HTML. NSCache is thread-safe.
    private static let rendered: NSCache<NSString, NSString> = { let cache = NSCache<NSString, NSString>(); cache.countLimit = 4000; return cache }()
    public static func render(_ markdown: String) -> String {
        // Code links depend on the page, so that rendering isn't cached here.
        if codeLinks != nil { return renderUncached(markdown) }
        let key = (LedgerMath.current.map { $0.id + "\u{0}" } ?? "") + markdown
        if let html = rendered.object(forKey: key as NSString) { return html as String }
        let html = renderUncached(markdown)
        rendered.setObject(html as NSString, forKey: key as NSString)
        return html
    }
    /// What a Review page adds around a content step's blocks (#417), so the reviewer can
    /// comment on their source lines: `open` gives the HTML at the start of each top-level
    /// block (each item of a top-level list), `after` what follows it inside, such as its
    /// comment threads. Lines are 1-based, of the Markdown with `\r\n` read as `\n`.
    public struct SourceBlocks {
        public var open: (ClosedRange<Int>) -> String
        public var after: (ClosedRange<Int>) -> String
        public init(open: @escaping (ClosedRange<Int>) -> String, after: @escaping (ClosedRange<Int>) -> String) { self.open = open; self.after = after }
    }
    /// The Markdown with each top-level block wrapped in `<div class="tb" data-s data-e>`
    /// (a list's items are `<li class="tb" …>`), holding `blocks`' HTML. Not cached.
    public static func render(_ markdown: String, blocks: SourceBlocks) -> String { renderUncached(markdown, blocks: blocks) }
    private static func renderUncached(_ markdown: String, blocks: SourceBlocks? = nil) -> String {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var result = "", i = 0
        func indentOf(_ line: String) -> Int { line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } }
        while i < lines.count {
            let line = lines[i], trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { i += 1; continue }
            // With `blocks`, a block other than a list is rendered alone, then wrapped with its source lines.
            let start = i, wrap = blocks != nil && listItem(trimmed) == nil
            var before = ""
            if wrap { swap(&before, &result) }
            repeat {
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    let fence = String(trimmed.prefix(3)); i += 1; var code: [String] = []
                    while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { code.append(lines[i]); i += 1 }
                    result += "<pre><code>" + escape(code.joined(separator: "\n")) + "</code></pre>"; if i < lines.count { i += 1 }; continue
                }
                // A display block (#317): `$$` or `\[` opening a line, closed on it or a later line.
                if let math = LedgerMath.current, let block = LedgerMath.block(lines, at: i) {
                    result += math.render(block.tex, true) ?? "<p>" + escape(lines[i..<block.next].joined(separator: "\n")).replacingOccurrences(of: "\n", with: "<br>") + "</p>"
                    i = block.next; continue
                }
                let heading = trimmed.prefix { $0 == "#" }.count
                if (1...6).contains(heading), trimmed.dropFirst(heading).first == " " {
                    result += "<h\(heading)>" + inline(String(trimmed.dropFirst(heading + 1))) + "</h\(heading)>"; i += 1; continue
                }
                if ["---", "***", "___"].contains(trimmed) { result += "<hr>"; i += 1; continue }
                if trimmed.hasPrefix(">") {
                    var quote: [String] = []
                    while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") { quote.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces)); i += 1 }
                    result += "<blockquote>" + render(quote.joined(separator: "\n")) + "</blockquote>"; continue
                }
                if i + 1 < lines.count, line.contains("|"), tableSeparator(lines[i + 1]) {
                    let headers = cells(line); i += 2
                    result += "<div class=\"table\"><table><thead><tr>" + headers.map { "<th>" + inline($0) + "</th>" }.joined() + "</tr></thead><tbody>"
                    while i < lines.count && lines[i].contains("|") && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        // Rows are padded or cut to the header's width, as on GitHub.
                        let row = cells(lines[i]), fitted = row.prefix(headers.count) + Array(repeating: "", count: max(0, headers.count - row.count))
                        result += "<tr>" + fitted.map { "<td>" + inline($0) + "</td>" }.joined() + "</tr>"; i += 1
                    }
                    result += "</tbody></table></div>"; continue
                }
                if listItem(trimmed) != nil {
                    // An item indented past the one above it starts a sublist inside that item (#115).
                    // Blank lines between items keep one list, so numbering continues (#133).
                    var open: [(indent: Int, tag: String)] = []
                    // With `blocks`: what goes at the end of the top-level item that's open.
                    var pendingAfter = ""
                    while i < lines.count {
                        var next = i
                        while next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
                        guard next < lines.count, let item = listItem(lines[next].trimmingCharacters(in: .whitespaces)) else { break }
                        i = next
                        let indent = indentOf(lines[i])
                        let tag = item.ordered ? "ol" : "ul"
                        // An ordered list keeps its first item's number, as on GitHub.
                        let opening = !item.ordered ? "<ul>" : item.start == 1 ? "<ol>" : "<ol start=\"\(item.start)\">"
                        if let last = open.last, indent > last.indent {
                            result += opening; open.append((indent, tag))
                        } else if !open.isEmpty {
                            while open.count > 1, indent < open[open.count - 1].indent { result += "</li></\(open.removeLast().tag)>" }
                            if open.count == 1 { result += pendingAfter; pendingAfter = "" }
                            result += "</li>"
                            if open[open.count - 1].tag != tag { result += "</\(open.removeLast().tag)>" + opening; open.append((indent, tag)) }
                        } else {
                            result += opening; open.append((indent, tag))
                        }
                        var body = item.text
                        if body.hasPrefix("[ ] ") { body = "☐ " + body.dropFirst(4) }
                        if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") { body = "☑ " + body.dropFirst(4) }
                        if let blocks, open.count == 1 {
                            // A top-level item and its sublists, up to the next top-level item.
                            var end = i, j = i + 1
                            while j < lines.count {
                                let next = lines[j].trimmingCharacters(in: .whitespaces)
                                if next.isEmpty { j += 1; continue }
                                guard listItem(next) != nil, indentOf(lines[j]) > open[0].indent else { break }
                                end = j; j += 1
                            }
                            let range = (i + 1)...(end + 1)
                            result += "<li class=\"tb\" data-s=\"\(range.lowerBound)\" data-e=\"\(range.upperBound)\">" + blocks.open(range) + inline(body)
                            pendingAfter = blocks.after(range)
                        } else { result += "<li>" + inline(body) }
                        i += 1
                    }
                    while let level = open.popLast() { if open.isEmpty { result += pendingAfter }; result += "</li></\(level.tag)>" }
                    continue
                }
                // Preserve authored line breaks, including multi-paragraph replies.
                result += "<p>" + inline(line) + "</p>"; i += 1
            } while false
            if wrap, let blocks {
                let range = (start + 1)...max(start + 1, i)
                result = before + "<div class=\"tb\" data-s=\"\(range.lowerBound)\" data-e=\"\(range.upperBound)\">" + blocks.open(range) + result + blocks.after(range) + "</div>"
            }
        }
        return result
    }
    private static func listItem(_ text: String) -> (ordered: Bool, start: Int, text: String)? {
        for prefix in ["- ", "* ", "+ "] where text.hasPrefix(prefix) { return (false, 1, String(text.dropFirst(2))) }
        if let range = text.range(of: #"^\d{1,9}[.)]\s+"#, options: .regularExpression) {
            return (true, Int(text.prefix { $0.isNumber }) ?? 1, String(text[range.upperBound...]))
        }
        return nil
    }
    /// Splits a table row on unescaped pipes. Only one pipe at each end is the row's border,
    /// so empty cells there keep their column (#211). `\|` is a literal pipe in the cell.
    private static func cells(_ text: String) -> [String] {
        var row = Substring(text.trimmingCharacters(in: .whitespaces))
        if row.hasPrefix("|") { row = row.dropFirst() }
        var result: [String] = [], cell = "", escaped = false, closed = false
        for character in row {
            closed = false
            if escaped { cell += character == "|" ? "|" : "\\" + String(character); escaped = false }
            else if character == "\\" { escaped = true }
            else if character == "|" { result.append(cell); cell = ""; closed = true }
            else { cell.append(character) }
        }
        if escaped { cell += "\\" }
        // A pipe that ends the row closes the last cell rather than opening an empty one.
        if !closed || result.isEmpty { result.append(cell) }
        return result.map { $0.trimmingCharacters(in: .whitespaces) }
    }
    private static func tableSeparator(_ text: String) -> Bool {
        let parts = cells(text)
        return !parts.isEmpty && parts.allSatisfy { $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil }
    }
    /// `sources` are the page's image (and media) sources for its Content-Security-Policy.
    /// Cells use `break-word`: the body's `anywhere` also shrinks a cell's minimum width to one
    /// character, so a short column beside a long one broke after every letter (#251).
    public static func document(_ body: String, theme: WorkspaceTheme = .classic, fontSize: Double = 15, style: String = "", sources: String = "img-src https: http: ymux-asset:") -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \(sources)\(LedgerMath.fontPolicy); style-src 'unsafe-inline'; script-src 'none'; base-uri 'none'; form-action 'none'">
        <style>
        :root{color-scheme:\(theme.isLightAppearance ? "light" : "dark");font-size:\(Settings.textSize(fontSize, default: 15))px}*{box-sizing:border-box}body{margin:0;padding:20px;background:#\(theme.background);color:#\(theme.color(.text));font:1rem/1.6 -apple-system,BlinkMacSystemFont,sans-serif;overflow-wrap:anywhere}a{color:#\(theme.color(.link));text-decoration:none}a:hover{text-decoration:underline}p{margin:.55em 0}h1,h2,h3,h4{line-height:1.3;margin:1em 0 .5em}h1{font-size:1.714rem}h2{font-size:1.429rem}h3{font-size:1.214rem}pre{overflow:auto;background:#\(theme.code);padding:14px;border-radius:7px;white-space:pre;overflow-wrap:normal}code{font:0.857rem/1.6 ui-monospace,monospace;background:#\(theme.code);border-radius:3px;padding:2px 4px}pre code{padding:0}blockquote{margin:12px 0;padding:2px 14px;border-left:3px solid #\(theme.color(.border));color:#\(theme.color(.secondaryText))}img{display:block;max-width:100%;height:auto;margin:12px 0;border-radius:7px}hr{border:0;border-top:1px solid #\(theme.color(.border));margin:18px 0}ul,ol{padding-left:24px}.table{overflow:auto}table{border-collapse:collapse;font-size:0.929rem}td,th{border:1px solid #\(theme.color(.border));padding:6px 10px;text-align:left;overflow-wrap:break-word}.entry{border:1px solid #\(theme.color(.border));border-radius:10px;margin:0 0 18px;overflow:hidden;background:#\(theme.surface)}.byline{padding:10px 14px;background:#\(theme.raised);font-size:0.857rem;color:#\(theme.color(.secondaryText));display:flex;gap:8px;flex-wrap:wrap}.byline strong{color:#\(theme.color(.text))}.content{padding:10px 16px 15px}.human{border-left:3px solid #\(theme.accent)}.entry.target{border-color:#\(theme.accent);box-shadow:0 0 0 1px #\(theme.accent)}.action{border-top:1px solid #\(theme.color(.border));margin-top:12px;padding-top:12px}.controls{display:flex;gap:10px;margin-top:10px;flex-wrap:wrap}.controls a{border:1px solid #\(theme.color(.border));border-radius:6px;padding:4px 12px;color:#\(theme.color(.text));font-size:0.857rem}.controls a.complete{border-color:#\(theme.color(.success));color:#\(theme.color(.success))}.muted{color:#\(theme.color(.mutedText));font-size:0.857rem}.comment-controls{display:flex;gap:14px;margin-top:12px;font-size:0.857rem}.comment-controls a{color:#\(theme.color(.secondaryText))}.thread-gap{display:flex;align-items:center;justify-content:center;gap:12px;flex-wrap:wrap;margin:0 0 18px;padding:14px;border:1px dashed #\(theme.color(.border));border-radius:8px}.thread-gap a{font-weight:600}.section{margin:20px 0 10px;color:#\(theme.color(.secondaryText))} @media(max-width:450px){body{padding:12px}.content{padding:8px 12px}}\(LedgerMath.pageStyle)\(style)
        \(GoalMentionHTML.style(theme))
        </style></head><body>\(body)<div id="end"></div></body></html>
        """
    }
}
