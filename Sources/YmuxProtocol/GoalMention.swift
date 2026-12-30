import Foundation

/// A goal an agent's text mentions (#478), as it is now: what a goal link or a bare goal ID shows
/// in place of what the agent wrote. Shared by the Mac app and the iPhone app.
public struct GoalMention: Equatable, Sendable {
    /// The sidebar's statuses, and a goal nobody has.
    public enum Status: String, Sendable, CaseIterable {
        case needsYou, working, waiting, idle, snoozed, done, notFound
        /// The sidebar's word for it.
        public var title: String {
            switch self {
            case .needsYou: "Needs you"
            case .working: "Working"
            case .waiting: "Waiting"
            case .idle: "Idle"
            case .snoozed: "Snoozed"
            case .done: "Done"
            case .notFound: "Not found"
            }
        }
        /// The SF Symbol of the sidebar's mark, for native text.
        public var symbol: String? {
            switch self {
            case .needsYou, .working: "circle.fill"
            case .waiting: "clock"
            case .idle: "circle"
            case .snoozed: "moon.zzz"
            case .done: "checkmark"
            case .notFound: nil
            }
        }
        /// Whether the text says it beside the mark. An open goal moves between working, waiting
        /// and idle all day, so those have only a mark, which keeps the text around it still.
        public var isWritten: Bool { self == .needsYou || self == .snoozed || self == .done || self == .notFound }
    }
    /// The goal's whole ID; nil when no goal was found.
    public var goalID: String?
    /// The goal's current title, or the short form of an ID nobody has.
    public var title: String
    public var status: Status
    /// The goal's host, when it isn't the host of the page that mentions it.
    public var host: String?
    /// Its host isn't connected: the rest is what ymux last knew.
    public var offline: Bool
    /// More for the tooltip, such as hosts that couldn't be asked.
    public var note: String?

    public init(goalID: String?, title: String, status: Status, host: String? = nil, offline: Bool = false, note: String? = nil) {
        self.goalID = goalID; self.title = title; self.status = status; self.host = host; self.offline = offline; self.note = note
    }

    /// An ID no goal has.
    public static func notFound(_ id: String, note: String? = nil) -> GoalMention {
        GoalMention(goalID: nil, title: GoalReference.short(id), status: .notFound, note: note)
    }

    /// Longest title shown in a sentence; the tooltip has all of it.
    public static let titleLimit = 80
    public var shownTitle: String {
        let line = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count <= Self.titleLimit ? line : line.prefix(Self.titleLimit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }
    /// What follows the title: the host, a written status and "offline", each after a dot that a
    /// line break doesn't leave behind.
    public var suffix: String {
        [host, status.isWritten ? status.title.lowercased().replacingOccurrences(of: " ", with: "\u{00A0}") : nil, offline ? "offline" : nil].compactMap { $0 }.map { " ·\u{00A0}" + $0 }.joined()
    }
    /// For a tooltip and VoiceOver. `label` is what the agent called the goal, shown when that isn't its title.
    public func help(label: String? = nil) -> String {
        var lines: [String] = []
        if status == .notFound {
            lines.append("No goal with the ID \(title) was found" + (label.map { ": “\($0)”" } ?? "") + ".")
        } else {
            lines.append(title)
            lines.append(status.title + (host.map { " on " + $0 } ?? "") + (offline ? ", when its host was last connected" : ""))
            if let label, label != title { lines.append("Written as “\(label)”") }
        }
        if let note { lines.append(note) }
        return lines.joined(separator: "\n")
    }
    /// The goal's title for text that can't show the rest: menus, notifications, one-line previews.
    public var plain: String { status == .notFound ? title + " (not found)" : shownTitle }
}

/// The goal IDs an agent's text mentions (#478): the target of a `ymux://goal?id=<id>` link, or
/// a bare ID, a goal's whole UUID or its first 8 characters.
public enum GoalReference {
    /// The goal a `ymux://goal?id=<id>` link opens (#373).
    public static func goalID(_ url: URL) -> String? { target(url)?.id }

    public struct Target: Hashable, Sendable {
        public let id: String
        public let entryID: String?
    }

    /// The host is resolved by goal ID, even after a move. An entry always belongs to that goal.
    public static func target(_ url: URL) -> Target? {
        guard url.scheme?.lowercased() == "ymux", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.host?.lowercased() == "goal",
              parts.path.isEmpty || parts.path == "/", parts.user == nil, parts.password == nil, parts.port == nil,
              let items = parts.queryItems, (1...2).contains(items.count),
              let id = items.first(where: { $0.name == "id" })?.value, valid(id) else { return nil }
        let entry = items.first { $0.name == "entry" }?.value
        guard items.count == 1 || entry.map(valid) == true else { return nil }
        return Target(id: id, entryID: entry)
    }
    private static func valid(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
    package static func address(_ id: String, entryID: String?) -> String {
        "ymux://goal?id=" + id + (entryID.map { "&entry=" + $0 } ?? "")
    }
    public static func url(_ id: String, entryID: String? = nil) -> URL? {
        URL(string: address(id, entryID: entryID))
    }

    public static func label(_ title: String, entryID: String?) -> String {
        entryID == nil ? title : title + " · message"
    }

    /// A markdown link that opens a goal's discussion on whichever host has it.
    /// Keep the label readable when pasted as plain text. Brackets are
    /// entities: `\[…\]`, like `\(…\)`, is math in a discussion (#317).
    public static func markdownLink(title: String, id: String, entryID: String? = nil) -> String {
        let label = title.split(whereSeparator: \.isNewline).joined(separator: " ")
            .replacingOccurrences(of: #"([\\`*_<>~&$|])"#, with: #"\\$1"#, options: .regularExpression)
            .replacingOccurrences(of: "[", with: "&#91;").replacingOccurrences(of: "]", with: "&#93;")
        return "[\(Self.label(label, entryID: entryID))](\(address(id, entryID: entryID)))"
    }

    /// An ID as the app writes it in a sentence: a UUID's first 8 characters.
    public static func short(_ id: String) -> String { isUUID(id.utf8) ? String(id.prefix(8)) : id }

    /// Whether `text` is a whole goal ID or the 8 characters agents shorten it to.
    public static func isBareID(_ text: String) -> Bool { isBareID(text.utf8) }
    private static func isBareID(_ text: some Collection<UInt8>) -> Bool { isPrefix(text) || isUUID(text) }
    public static func isPrefix(_ text: some Collection<UInt8>) -> Bool { text.count == 8 && text.allSatisfy(isHex) }
    public static func isUUID(_ text: some Collection<UInt8>) -> Bool {
        text.count == 36 && text.enumerated().allSatisfy { [8, 13, 18, 23].contains($0.offset) ? $0.element == UInt8(ascii: "-") : isHex($0.element) }
    }
    private static func isHex(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...70).contains(c) || (97...102).contains(c) }
    private static func isWord(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) || c == UInt8(ascii: "_") || c == UInt8(ascii: "-") }

    /// The bare goal IDs in prose. An ID stands alone: a longer word or hex string (a commit, a
    /// slug), a path, a file name, a URL's parts and a `#` color aren't one. CJK text and
    /// punctuation may touch it. The caller leaves out code and links.
    public static func bareIDs(in text: String) -> [Range<String.Index>] {
        var text = text
        return text.withUTF8 { bytes -> [Range<Int>] in
            var found: [Range<Int>] = [], i = 0
            while i < bytes.count {
                guard isWord(bytes[i]) else { i += 1; continue }
                let start = i
                while i < bytes.count, isWord(bytes[i]) { i += 1 }
                guard i - start == 8 || i - start == 36, isBareID(bytes[start..<i]) else { continue }
                if start > 0, #"/\.=&?#@%+~$"#.utf8.contains(bytes[start - 1]) { continue }
                if i < bytes.count {
                    if #"/\=@"#.utf8.contains(bytes[i]) { continue }
                    if bytes[i] == UInt8(ascii: "."), i + 1 < bytes.count, isWord(bytes[i + 1]) { continue }
                }
                found.append(start..<i)
            }
            return found
        }.map { text.utf8.index(text.startIndex, offsetBy: $0.lowerBound)..<text.utf8.index(text.startIndex, offsetBy: $0.upperBound) }
    }

    /// Candidate Markdown and bare URLs. The URL parser above validates each match.
    package static let pattern = #"ymux://goal/?\?[a-z0-9=&-]+"#
    private static let link = try! NSRegularExpression(pattern: #"\[((?:\\.|[^\[\]\\\n])*)\]\(<?(\#(pattern))>?\)"#, options: .caseInsensitive)
    /// Markdown with each goal link replaced by plain words: `title` of its ID, or its label
    /// when that's nil. For text that doesn't render Markdown, such as a notification.
    public static func plainLinks(_ markdown: String, title: (String) -> String? = { _ in nil }) -> String {
        guard markdown.range(of: "ymux://goal", options: .caseInsensitive) != nil else { return markdown }
        let ns = markdown as NSString, output = NSMutableString(string: markdown)
        for match in link.matches(in: markdown, range: NSRange(location: 0, length: ns.length)).reversed() {
            let label = ns.substring(with: match.range(at: 1)).replacingOccurrences(of: #"\\([!-/:-@\[-`{-~])"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: "&#91;", with: "[").replacingOccurrences(of: "&#93;", with: "]")
            guard let target = URL(string: ns.substring(with: match.range(at: 2))).flatMap(target) else { continue }
            output.replaceCharacters(in: match.range, with: title(target.id).map { Self.label($0, entryID: target.entryID) } ?? label)
        }
        return output as String
    }
}

#if canImport(Darwin)
extension AttributedString {
    /// What the text mentions, in order: a run's goal link or a bare ID in prose, and an inline
    /// code span that is only an ID (agents write `5EEDF00D`). Existing links stay as they are.
    public struct GoalMentionSpan {
        public let range: Range<AttributedString.Index>
        public let target: GoalReference.Target
        public var id: String { target.id }
        public var entryID: String? { target.entryID }
        /// A link's label; nil for a bare ID, which stays as written unless a goal has it.
        public let label: String?
        public let isCode: Bool
    }
    public var goalMentions: [GoalMentionSpan] {
        var spans: [GoalMentionSpan] = []
        // One link can have several runs (part of its label is bold or code).
        for (link, range) in runs[\.link] {
            guard let link, let target = GoalReference.target(link) else { continue }
            spans.append(GoalMentionSpan(range: range, target: target, label: String(characters[range]), isCode: false))
        }
        let text = String(characters)
        guard text.utf8.count >= 8 else { return spans }
        func index(_ position: String.Index) -> AttributedString.Index { characters.index(startIndex, offsetBy: text.distance(from: text.startIndex, to: position)) }
        for found in GoalReference.bareIDs(in: text) {
            let range = index(found.lowerBound)..<index(found.upperBound)
            let codes = self[range].runs.map { ($0.inlinePresentationIntent?.contains(.code) ?? false, $0.link == nil) }
            guard codes.allSatisfy({ $0.1 && !$0.0 }) else { continue }
            spans.append(GoalMentionSpan(range: range, target: .init(id: String(text[found]), entryID: nil), label: nil, isCode: false))
        }
        for (intent, range) in runs[\.inlinePresentationIntent] where intent?.contains(.code) == true {
            let code = String(characters[range])
            guard GoalReference.isBareID(code), self[range].runs.allSatisfy({ $0.link == nil }) else { continue }
            spans.append(GoalMentionSpan(range: range, target: .init(id: code, entryID: nil), label: nil, isCode: true))
        }
        return spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }
}
#endif
