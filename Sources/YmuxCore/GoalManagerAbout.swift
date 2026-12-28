import Foundation
import YmuxProtocol

/// What a message to the goal manager is about when it's written beside an Inbox item (#398): the
/// item's goal (with its host, for a remote one) and its request. The message starts with a line
/// that links the goal, so the manager can read it and the discussion shows where it came from.
public struct GoalManagerAbout: Equatable, Sendable {
    public let goalID: String
    public let goalTitle: String
    /// A remote goal's host; nil on this Mac.
    public let hostName: String?
    /// The request the item is, as written (markdown).
    public let request: String?
    public init(goalID: String, goalTitle: String, hostName: String?, request: String?) {
        self.goalID = goalID; self.goalTitle = goalTitle; self.hostName = hostName; self.request = request
    }
    /// The request on one line, its links as their text, at most `limit` characters. (Not
    /// `LedgerMarkdown.plainInline`: Linux's Foundation leaves links in it.)
    static func oneLine(_ markdown: String, limit: Int = 200) -> String {
        let unlinked = markdown.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        let plain = unlinked.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return plain.count > limit ? String(plain.prefix(limit - 1)) + "…" : plain
    }
    /// For the chip that shows it: the goal, then the request.
    public var label: String { [goalTitle, request.map { Self.oneLine($0, limit: 80) }].compactMap { $0 }.joined(separator: " · ") }
    /// The message as the goal manager gets it.
    public func message(_ text: String) -> String {
        var line = "About " + GoalReference.markdownLink(title: goalTitle, id: goalID)
        if let hostName { line += " on " + hostName }
        if let request, !request.isEmpty { line += ", its request “" + Self.oneLine(request) + "”" }
        return line + ":\n\n" + text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
