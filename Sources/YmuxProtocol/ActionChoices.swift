import Foundation

/// A request's fixed answers (#400). A lead gives them with `ymux_update_goal`'s
/// `action_choices`, and the user answers with a tap instead of typing. The answer is an
/// ordinary action reply: its text is the chosen option, or a list of the selected options.
/// Stored and sent by the request's text, as everything else about a request is.
public struct ActionChoices: Codable, Sendable, Equatable, Hashable {
    /// Each one inline Markdown, and an answer as it stands.
    public var options: [String]
    /// The user may choose several (nil: one).
    public var multiple: Bool?
    public init(options: [String], multiple: Bool? = nil) { self.options = options; self.multiple = multiple }
    public var allowsSeveral: Bool { multiple == true }

    /// How many options a request can have, and how long each can be.
    public static let optionCount = 2...6
    public static let optionLength = 120

    /// Formats the selected options in their original order, once each.
    public func reply(choosing indices: [Int]) -> String? {
        let picked = options.indices.filter(indices.contains)
        guard let first = picked.first else { return nil }
        if !allowsSeveral { return options[first] }
        return picked.map { "- " + options[$0] }.joined(separator: "\n")
    }

    /// The options a reply chose: those its first paragraph names, one per line ("- " before
    /// each when there are several). Also reads historical replies that included a note.
    public func chosen(by reply: String) -> [Int] {
        let first = reply.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n\n").first ?? ""
        if !allowsSeveral, let index = options.firstIndex(of: first) { return [index] }
        let lines = first.split(separator: "\n").map { line -> String in
            let text = line.trimmingCharacters(in: .whitespaces)
            return (text.hasPrefix("- ") ? String(text.dropFirst(2)) : text).trimmingCharacters(in: .whitespaces)
        }
        return options.indices.filter { lines.contains(options[$0]) }
    }
}

/// Pairs a request with the first reply to that posting, even when a lead asks
/// again using the same text. Record the discussion from oldest to newest.
public struct ActionChoiceHistory: Equatable {
    public private(set) var lastAsked: [String: String] = [:]
    public private(set) var replies: [String: [String: String]] = [:]

    public init() {}

    public mutating func record(entryID: String, actions: [String], replyTo: String?, body: String) {
        for action in actions { lastAsked[action] = entryID }
        if let action = replyTo, let asker = lastAsked[action], replies[asker]?[action] == nil {
            replies[asker, default: [:]][action] = body
        }
    }
}
