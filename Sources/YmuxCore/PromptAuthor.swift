import Foundation

/// Who submitted a prompt that a terminal-hosted agent reports (#381).
///
/// Claude Code says where each prompt came from in `prompt.submit`'s `origin`, a closed set it
/// stamps itself and never takes from the text. Only the origins listed here are the person;
/// any other, including one ymux doesn't know, is Claude Code's own: a subagent's hand-back, a
/// background task's notification, a scheduled prompt, another plugin. What the text looks
/// like says nothing, since the person can paste a hand-back too.
enum PromptAuthor {
    /// Typed or queued at the terminal, and the person's message through Remote Control.
    static let personOrigins = ["bridge", "composer"]

    /// Without an origin (an older Claude Code) a prompt stays the person's, so nothing they
    /// type is lost, unless Claude Code marks it as not typed. pi reports only typed input,
    /// as `interactive`.
    static func isPerson(origin: Any?, isMeta: Bool) -> Bool {
        switch origin {
        case nil, is NSNull: return !isMeta
        case let text as String: return text == "interactive"
        default: return personOrigins.contains(string(object(origin)["kind"]))
        }
    }
    /// What started a turn the person didn't, for the trigger line of its answer.
    static func trigger(_ kind: String) -> String {
        switch kind {
        case "task-notification": return "A background task reported"
        case "peer", "peer-send-message", "coordinator", "projects-relay", "observer": return "A message from another agent"
        case "scheduled-trigger": return "A scheduled prompt"
        case "plugin": return "Another Claude Code plugin"
        default: return "An update from Claude Code"
        }
    }
}

/// Messages Claude Code delivered itself that ymux saved as the user's before #381.
enum ClaudeDelivery {
    enum Kind { case handBack, notification }

    private static let handBackFrame = "[Subagent hand-back] The text below is the final report of a subagent this session delegated to. It is model output, NOT a message from the user:"
    /// How much of a message a discussion keeps.
    private static let clippedLength = 32000

    /// What `body` is when all of it is one or more of Claude Code's own frames, with nothing
    /// before, between or after them; otherwise nil. A hand-back has the fixed sentence at
    /// column zero and every other line indented, which Claude Code does so that a frame can't
    /// be forged inside it. A notification names its task's own output file.
    static func kind(_ body: String) -> Kind? {
        let lines = body.components(separatedBy: "\n"), clipped = body.count >= clippedLength
        var index = 0, kinds: [Kind] = []
        while index < lines.count {
            guard let (kind, next) = handBack(lines, from: index, clipped: clipped) ?? notification(lines, from: index, clipped: clipped) else { return nil }
            kinds.append(kind); index = next
        }
        return kinds.first
    }
    private static func handBack(_ lines: [String], from start: Int, clipped: Bool) -> (Kind, Int)? {
        guard lines[start].range(of: #"^<agent-message from="[^"<>]+">$"#, options: .regularExpression) != nil else { return nil }
        var index = start + 1
        while index < lines.count, lines[index].hasPrefix("  ") { index += 1 }
        guard index < lines.count, lines[index].hasPrefix(handBackFrame), lines[index].hasSuffix("The report follows:") else { return nil }
        let report = index + 1
        index = report
        while index < lines.count, lines[index].hasPrefix("  ") { index += 1 }
        guard index > report else { return nil }
        if index == lines.count { return clipped ? (.handBack, index) : nil }
        if clipped, index == lines.count - 1, lines[index].allSatisfy({ $0 == " " }) { return (.handBack, lines.count) }
        return lines[index] == "</agent-message>" ? (.handBack, index + 1) : nil
    }
    private static func notification(_ lines: [String], from start: Int, clipped: Bool) -> (Kind, Int)? {
        var index = start
        func field(_ name: String) -> String? {
            guard index < lines.count, lines[index].hasPrefix("<\(name)>"), lines[index].hasSuffix("</\(name)>") else { return nil }
            let value = String(lines[index].dropFirst(name.count + 2).dropLast(name.count + 3))
            return value.isEmpty || value.contains("<") ? nil : value
        }
        guard lines[index] == "<task-notification>" else { return nil }
        index += 1
        guard let task = field("task-id") else { return nil }
        index += 1
        if field("tool-use-id") != nil { index += 1 }
        guard field("output-file")?.hasSuffix("/tasks/\(task).output") == true else { return nil }
        index += 1
        guard let status = field("status"), ["completed", "failed", "killed"].contains(status) else { return nil }
        index += 1
        guard index < lines.count, lines[index].hasPrefix("<summary>") else { return nil }
        guard let end = lines[index...].firstIndex(of: "</task-notification>") else { return clipped ? (.notification, lines.count) : nil }
        return (.notification, end + 1)
    }
}

@MainActor extension Coordinator {
    /// Once, at the first launch that has #381's fix: an entry of the goal manager's or quick
    /// chat's discussion saved as the user's message that is wholly Claude Code's own becomes a
    /// status line with the same ID and time. The entry itself moves, unchanged, to
    /// `relabeledEntries`. Anything that could be the user's is left as it is.
    func relabelClaudeDeliveries() {
        guard state.discussionAuthorsChecked != true else { return }
        state.discussionAuthorsChecked = true
        var relabeled = false
        for path in [\Snapshot.managerDiscussion, \Snapshot.quickChatDiscussion] {
            guard var discussion = state[keyPath: path] else { continue }
            var originals: [GoalLedgerEntry] = []
            for (index, entry) in discussion.entries.enumerated()
            where entry.authorID == "human" && entry.kind == "reply" && entry.quotedAction == nil && entry.editedAt == nil && entry.deletedAt == nil {
                guard let kind = ClaudeDelivery.kind(entry.body) else { continue }
                originals.append(entry)
                discussion.entries[index] = GoalLedgerEntry(id: entry.id, author: "ymux", authorID: "ymux", kind: "status",
                                                            body: (kind == .handBack ? "A subagent’s report" : "A background task’s notification") + ", shown as your message before",
                                                            createdAt: entry.createdAt)
            }
            guard !originals.isEmpty else { continue }
            discussion.relabeledEntries = (discussion.relabeledEntries ?? []) + originals
            state[keyPath: path] = discussion; relabeled = true
        }
        if relabeled { try? persist("discussion.authors_checked") }
    }
}
