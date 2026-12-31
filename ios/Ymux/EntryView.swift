import SwiftUI
import YmuxProtocol

/// The discussion's posts, oldest first, set apart as the Mac's discussion sets them (#296),
/// with the boundaries ranked as a conversation's are (#297):
/// - A change of turn, where you reply or the lead answers you, is the strongest: your posts
///   are tinted bands across the whole screen, with space above and below, and their text
///   lines up with the agents' text, so they're as wide as the posts around them.
/// - Any other post after a post (the lead carrying on, another agent, ymux's line among them)
///   is a rule as wide as the text, from the page's margin to its margin. The same author's
///   rule used to start where the author's name starts, as iOS lists separate rows of one
///   group, which looked ragged (#300); the turn's band, edge to edge, still reads stronger.
/// Posts by the same author aren't grouped: each keeps its header, so where one ends and who
/// wrote the next is always on screen.
struct DiscussionEntries<Row: View>: View {
    let entries: [HostAPI.Entry]
    @ViewBuilder let row: (HostAPI.Entry) -> Row
    init<S: Sequence>(entries: S, @ViewBuilder row: @escaping (HostAPI.Entry) -> Row) where S.Element == HostAPI.Entry {
        self.entries = Array(entries); self.row = row
    }
    var body: some View {
        // Eager, as the goal page needs (DiscussionWindow): its height must be exact.
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.listID) { index, entry in
                if index > 0 { separator(EntrySeparation.boundary(entries[index - 1], entry)) }
                row(entry)
            }
        }.background(DiscussionPosition(entries: entries))
    }

    /// 1 pt rather than a hairline: on black the hairline was fainter than the gap between a
    /// long post's paragraphs (#296).
    @ViewBuilder private func separator(_ boundary: EntrySeparation.Boundary) -> some View {
        let line = Rectangle().fill(Color(.separator)).frame(height: 1)
        switch boundary {
        case .none: EmptyView()
        case .rule: line
        case .betweenYourPosts:
            // Two of your posts in a row: one band, split by the same text-wide rule.
            line.modifier(YourBand())
        case .turn: Color.clear.frame(height: EntrySeparation.turnSpace)
        }
    }
}

/// SwiftUI keeps the same scroll offset when older posts are inserted. The existing
/// posts all move by the change in the stack's bottom edge, including any space
/// freed by the Show earlier button. Apply that delta in the same layout pass.
private struct DiscussionPosition: UIViewRepresentable {
    let entries: [HostAPI.Entry]
    func makeUIView(context: Context) -> Marker { Marker() }
    func updateUIView(_ view: Marker, context: Context) {
        view.entries = entries
        view.setNeedsLayout()
    }

    final class Marker: UIView {
        var entries: [HostAPI.Entry] = []
        private var previous: (count: Int, first: String, last: String, bottom: CGFloat)?
        override func layoutSubviews() {
            super.layoutSubviews()
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            guard let scroll = ancestor as? UIScrollView, let first = entries.first, let last = entries.last else {
                previous = nil
                return
            }
            let bottom = convert(bounds, to: scroll).maxY
            defer { previous = (entries.count, first.id, last.id, bottom) }
            guard let old = previous, entries.count > old.count, old.last == last.id,
                  entries[entries.count - old.count].id == old.first else { return }
            scroll.contentOffset.y += bottom - old.bottom
        }
    }
}

/// Your post's tint, across the whole screen: the band's text keeps the page's margin, so it
/// lines up with the agents' posts, and its edges run past the margin to the screen's. On black
/// the light appearance's tint was faint, so dark's is stronger.
struct YourBand: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, EntrySeparation.pageMargin)
            .background(Color.accentColor.opacity(colorScheme == .dark ? 0.2 : 0.14))
            .padding(.horizontal, -EntrySeparation.pageMargin)
    }
}

/// How posts are named and set apart (#296, #297).
enum EntrySeparation {
    /// The discussion page's margin, which your posts' bands run past.
    static let pageMargin: CGFloat = 16
    /// The header's avatar and the space after it.
    static let avatarSize: CGFloat = 26
    static let headerSpacing: CGFloat = 8
    /// The space between a turn's band and the agent's post beside it.
    static let turnSpace: CGFloat = 12

    /// The author as the Mac's discussion names them. A goal's lead writes under its
    /// conversation's title, "Goal · <goal title>", which the Mac shows as "Lead agent";
    /// the phone said "Goal · <goal title>" in bold, which read like the post's first line.
    /// A lead is the goal's current lead (`leadID`), or an earlier one by that title.
    static func name(_ entry: HostAPI.Entry, leadID: String?, agentName: String? = nil) -> String {
        if entry.authorID == "human" { return "You" }
        if entry.authorID == "ymux" || entry.authorID == "goal" { return entry.author }
        if let agentName { return agentName }
        if entry.authorID == leadID || entry.author.hasPrefix("Goal · ") { return "Lead agent" }
        return entry.author.isEmpty ? "Agent" : entry.author
    }
    /// The avatar's letter, as on the Mac: "Y" for you, else the name's initial.
    static func initial(_ name: String) -> String { name == "You" ? "Y" : String(name.prefix(1)).uppercased() }

    /// ymux's own line (#295), such as a background goal leaving Background or going back.
    static func isSystemLine(_ entry: HostAPI.Entry) -> Bool { entry.authorID == "ymux" && ["alert", "status"].contains(entry.kind) && entry.deletedAt == nil }
    static func isYours(_ entry: HostAPI.Entry) -> Bool { entry.authorID == "human" }
    /// The goal's description, on a card of its own.
    static func isCard(_ entry: HostAPI.Entry) -> Bool { entry.kind == "description" }

    enum Boundary: Equatable {
        /// Nothing drawn: beside the description's card, or between two of ymux's lines.
        case none
        /// An agent's post after an agent's, by the same author or another, or ymux's line among
        /// them: a rule as wide as the text (#300).
        case rule
        /// Your post after your post: the same rule inside the band.
        case betweenYourPosts
        /// You after an agent, or an agent after you: space around your band.
        case turn
    }

    /// What sets `below` apart from `above`. A turn change, between you and an agent, is the
    /// strongest; between agents' posts a rule shows where a post ends.
    static func boundary(_ above: HostAPI.Entry, _ below: HostAPI.Entry) -> Boundary {
        if isCard(above) || isCard(below) { return .none }
        switch (isYours(above), isYours(below)) {
        case (true, true): return .betweenYourPosts
        case (true, false), (false, true): return .turn
        default: break
        }
        if isSystemLine(above) && isSystemLine(below) { return .none }
        return .rule
    }
}

struct EntryView: View {
    let entry: HostAPI.Entry
    /// For the entry's images; without them, an image shows as its name.
    var model: AppModel? = nil
    var goalID = ""
    /// Only goal discussions have message links. Manager entries share this view.
    var goalTitle: String? = nil
    /// The goal's lead session, whose posts read "Lead agent".
    var leadID: String? = nil
    /// The name of every agent post, where only one agent writes (the goal manager).
    var agentName: String? = nil
    /// An answer to a turn ymux started (the goal manager's updates): muted, under what started it.
    var quiet = false
    var openChoices: [String: ActionChoices] = [:]
    var actionReplies: [String: String] = [:]
    var onChoiceSend: ((String) -> Void)? = nil
    @State private var copied = false
    @ScaledMetric(relativeTo: .subheadline) private var avatarSize: CGFloat = EntrySeparation.avatarSize

    private var name: String { EntrySeparation.name(entry, leadID: leadID, agentName: agentName) }
    private var mine: Bool { entry.authorID == "human" }

    var body: some View {
        if EntrySeparation.isSystemLine(entry) { withCopyLink(systemLine) }
        else if entry.kind == "description" { description }
        else if mine { message.padding(.vertical, 16).modifier(YourBand()) }
        else { message.padding(.vertical, 16) }
    }

    /// A quiet gray line with an icon, as the Mac shows it, rather than a message (#295).
    private var systemLine: some View {
        Label {
            (Text(entry.author).bold() + Text(" " + entry.markdown) + Text("  ") + Text(time).foregroundColor(.secondary.opacity(0.8)))
        } icon: {
            Image(systemName: entry.kind == "alert" ? "exclamationmark.triangle" : "rectangle.stack")
        }
        .font(.footnote).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4).padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("systemEntry")
    }

    /// The goal's description, which opens its discussion: a card labelled "Goal", as on the Mac.
    private var description: some View {
        let edited = entry.editedAt.map { " · Edited " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            withCopyLink(Text("Goal · " + time + edited).font(.caption.weight(.semibold)).textCase(.uppercase).foregroundStyle(.secondary))
            DiscussionText(markdown: entry.markdown, goalID: goalID, model: model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemFill).opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .padding(.vertical, 8)
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: 8) {
            withCopyLink(header)
            if quiet {
                Text("Update · in response to: " + (entry.quotedAction ?? "ymux")).font(.caption).foregroundStyle(.secondary)
            } else if let quoted = entry.quotedAction {
                MentionText(quoted).font(.callout).foregroundStyle(.secondary).padding(.leading, 8)
                    .overlay(alignment: .leading) { Rectangle().fill(.secondary.opacity(0.5)).frame(width: 2) }
            }
            if entry.deletedAt != nil { Text("Deleted").italic().foregroundStyle(.secondary) }
            else if quiet { EntryBody(entry: entry, goalID: goalID, model: model).foregroundStyle(.secondary) }
            else { EntryBody(entry: entry, goalID: goalID, model: model) }
            ForEach(entry.actions, id: \.self) { action in
                Label { MentionText(action) } icon: { Image(systemName: "hand.raised") }.font(.callout).foregroundStyle(.orange)
                if let model, let choices = openChoices[action] {
                    ChoiceButtons(model: model, goalID: goalID, action: action, choices: choices, compact: true, onSend: onChoiceSend)
                        .id(choices).padding(.leading, 28)
                } else if let choices = entry.actionChoices?[action] {
                    let chosen = actionReplies[action].map(choices.chosen) ?? []
                    let labels = choices.options.enumerated().map { index, option in
                        (chosen.contains(index) ? "✓ " : "") + String(MarkdownText.attributed(option).characters)
                    }
                    Text(labels.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
                        .accessibilityIdentifier(chosen.isEmpty ? "discussion-choices-history" : "discussion-choice-chosen")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    /// Who and when, on a row of its own above the post: the name in the subheadline's
    /// semibold, the time smaller and secondary, so neither reads as the post's first line.
    private var header: some View {
        HStack(alignment: .center, spacing: EntrySeparation.headerSpacing) {
            Text(EntrySeparation.initial(name))
                .font(.caption.weight(.semibold))
                .foregroundStyle(mine ? Color.white : Color.secondary)
                .frame(width: avatarSize, height: avatarSize)
                .background(mine ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(.systemGray5)), in: Circle())
                .accessibilityHidden(true)
            // One text, so at large sizes the time wraps under the name rather than squeezing it.
            (Text(name).font(.subheadline.weight(quiet ? .regular : .semibold)).foregroundColor(quiet ? .secondary : .primary)
             + Text("   " + time + (entry.editedAt != nil && entry.deletedAt == nil ? " · edited" : "")).font(.footnote).foregroundColor(.secondary))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("entryHeader")
    }

    /// Keep the link action beside the metadata so long presses in the body always select text (#538).
    @ViewBuilder private func withCopyLink(_ metadata: some View) -> some View {
        if let goalTitle, entry.deletedAt == nil {
            HStack(spacing: 4) {
                metadata
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = GoalReference.markdownLink(title: goalTitle, id: goalID, entryID: entry.id)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "link")
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 32).padding(.vertical, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.vertical, -6)
                .accessibilityLabel(copied ? "Link copied" : "Copy Link")
                .accessibilityIdentifier("copyMessageLink-\(entry.id)")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            }
        } else { metadata }
    }

    private var time: String { entry.createdAt.formatted(date: .abbreviated, time: .shortened) }
}
