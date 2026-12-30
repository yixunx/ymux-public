import SwiftUI
import YmuxProtocol

/// The paired Mac's goals as agent text shows them (#478), by ID. Kept apart from
/// `AppModel.goals`, so a post that mentions a goal is drawn again when a title or a status
/// changes, not on every change to a goal.
struct GoalMentionIndex: Equatable {
    private var mentions: [String: GoalMention] = [:]
    /// The goal with these first 8 characters; nil when several have them.
    private var prefixes: [String: String?] = [:]

    init(_ goals: [HostAPI.GoalSummary] = []) {
        for goal in goals {
            let id = goal.id.lowercased(), prefix = String(id.prefix(8))
            mentions[id] = GoalMention(goalID: goal.id, title: goal.title, status: GoalMention.Status(rawValue: goal.phase) ?? .idle)
            prefixes[prefix] = .some(prefixes.keys.contains(prefix) ? nil : id)
        }
    }
    /// The goal with this ID, or with this shortened one (`GoalReference.isBareID`).
    subscript(_ id: String) -> GoalMention? {
        let id = id.lowercased()
        return mentions[id] ?? (GoalReference.isPrefix(id.utf8) ? (prefixes[id] ?? nil).flatMap { mentions[$0] } : nil)
    }
}

/// Marks the goals a text mentions, so the marks outlive the block structure `MarkdownText` removes.
enum GoalMentionAttribute: AttributedStringKey {
    typealias Value = GoalReference.Target
    static let name = "ymux.goalMention"
}

enum GoalMentionMarks {
    /// `parsed` with each goal link and bare ID marked with its ID. Block by block: the blocks of
    /// parsed Markdown follow each other without a space. Code blocks stay as written.
    static func mark(_ parsed: AttributedString, source: String) -> AttributedString {
        guard source.range(of: "ymux://goal", options: .caseInsensitive) != nil || !GoalReference.bareIDs(in: source).isEmpty else { return parsed }
        var marked = parsed
        for (intent, range) in parsed.runs[\.presentationIntent] {
            if intent?.components.contains(where: { if case .codeBlock = $0.kind { true } else { false } }) == true { continue }
            let block = AttributedString(parsed[range])
            for span in block.goalMentions {
                let start = block.characters.distance(from: block.startIndex, to: span.range.lowerBound)
                let length = block.characters.distance(from: span.range.lowerBound, to: span.range.upperBound)
                let from = marked.characters.index(range.lowerBound, offsetBy: start)
                marked[from..<marked.characters.index(from, offsetBy: length)][GoalMentionAttribute.self] = span.target
            }
        }
        return marked
    }
}

/// Markdown as `Text`, with the goals it mentions as they are now (#478): the status's mark, the
/// current title as a link, and "needs you", "snoozed" or "done" in words. A goal the phone doesn't
/// have stays as the agent wrote it: it may be on one of the Mac's remote hosts.
struct MentionText: View {
    let text: AttributedString
    /// Off where the text is a choice to tap: the title shows, but doesn't open.
    var links = true
    @Environment(AppModel.self) private var model: AppModel?
    init(_ text: AttributedString, links: Bool = true) { self.text = text; self.links = links }
    init(_ markdown: String, links: Bool = true) { self.init(MarkdownText.attributed(markdown), links: links) }

    var body: some View {
        if let model, Self.mentionsGoals(text) { Self.text(text, goals: model.goalMentions, links: links) } else { Text(text) }
    }

    static func mentionsGoals(_ text: AttributedString) -> Bool { text.runs.contains { $0[GoalMentionAttribute.self] != nil } }

    enum Part: Equatable { case text(AttributedString), goal(GoalMention, title: AttributedString) }
    /// The text in order, each goal's mention with its title in the style of what it replaces.
    static func parts(_ text: AttributedString, goals: GoalMentionIndex) -> [Part] {
        var parts: [Part] = [], end = text.startIndex
        for (target, range) in text.runs[GoalMentionAttribute.self] {
            guard let target, let goal = goals[target.id], let goalID = goal.goalID else { continue }
            if end < range.lowerBound { parts.append(.text(AttributedString(text[end..<range.lowerBound]))) }
            var style = text[range].runs.first?.attributes ?? AttributeContainer()
            style.inlinePresentationIntent?.remove(.code)
            let entryID = target.entryID
            style.link = GoalReference.url(goalID, entryID: entryID)
            parts.append(.goal(goal, title: AttributedString(GoalReference.label(goal.shownTitle, entryID: entryID), attributes: style)))
            end = range.upperBound
        }
        if end < text.endIndex { parts.append(.text(AttributedString(text[end...]))) }
        return parts
    }
    static func text(_ text: AttributedString, goals: GoalMentionIndex, links: Bool = true) -> Text {
        parts(text, goals: goals).reduce(Text(verbatim: "")) { result, part in
            switch part {
            case .text(let text): return result + Text(text)
            case .goal(let goal, var title):
                if !links { title.link = nil }
                let mark = goal.status.symbol.map {
                    // A no-break space holds the mark to the title's first word.
                    Text(Image(systemName: $0)).font(.caption2).foregroundColor(color(goal.status)).accessibilityLabel(Text(goal.status.title))
                        + Text(verbatim: "\u{00A0}")
                } ?? Text(verbatim: "")
                return result + mark + Text(title) + Text(verbatim: goal.suffix).foregroundColor(.secondary)
            }
        }
    }
    /// The words alone, for a one-line preview, and for measuring a table's columns.
    static func plain(_ text: AttributedString, goals: GoalMentionIndex?, marks: Bool = false) -> AttributedString {
        guard let goals, mentionsGoals(text) else { return text }
        return parts(text, goals: goals).reduce(into: AttributedString()) { result, part in
            switch part {
            case .text(let text): result += text
            case .goal(let goal, let title): result += marks ? AttributedString("● ") + title + AttributedString(goal.suffix) : title
            }
        }
    }
    /// `PhaseDot`'s colors.
    private static func color(_ status: GoalMention.Status) -> Color {
        switch status {
        case .needsYou: .orange
        case .working: .green
        case .waiting: .blue
        default: .secondary
        }
    }
}

/// Opens a goal link in this tab, so Back returns to the text it's in.
private struct OpensGoals: ViewModifier {
    let model: AppModel
    let open: (String) -> Void
    @Environment(\.openURL) private var openURL
    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            guard let target = GoalReference.target(url) else { openURL(url); return .handled }
            model.openGoal(linked: target, open)
            return .handled
        })
    }
}
extension View {
    /// On a tab's navigation stack: `open` pushes the goal.
    func opensGoals(_ model: AppModel, open: @escaping (String) -> Void) -> some View { modifier(OpensGoals(model: model, open: open)) }
}
