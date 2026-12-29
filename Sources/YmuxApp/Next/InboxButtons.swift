import SwiftUI
import YmuxCore

private struct InboxBackdropKey: EnvironmentKey { static let defaultValue: String? = nil }
private struct InboxShortcutColorKey: EnvironmentKey { static let defaultValue: Color? = nil }
extension EnvironmentValues {
    var inboxBackdrop: String? {
        get { self[InboxBackdropKey.self] }
        set { self[InboxBackdropKey.self] = newValue }
    }
    fileprivate var inboxShortcutColor: Color? {
        get { self[InboxShortcutColorKey.self] }
        set { self[InboxShortcutColorKey.self] = newValue }
    }
}

/// Every button of Inbox mode: one size, one padding, one corner, whatever it's for, so a column
/// or a row of them lines up (#380). Drawn here since the system's bordered style and
/// `FilledButtonStyle` have different paddings and heights, and menus a third.
struct InboxButtonStyle: ButtonStyle {
    enum Level {
        /// Tinted: what the item asks for, or going on once it's handled.
        case attention, accent
        case secondary
        /// No background until the pointer is over it.
        case quiet
    }
    var level: Level = .secondary
    /// In the bar and the header.
    var compact = false
    static let height: CGFloat = 30, compactHeight: CGFloat = 24, padding: CGFloat = 10, compactPadding: CGFloat = 8, radius: CGFloat = 6
    func makeBody(configuration: Configuration) -> some View { Face(level: level, compact: compact, pressed: configuration.isPressed, label: configuration.label) }

    private struct Face<L: View>: View {
        let level: Level, compact: Bool, pressed: Bool, label: L
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.workspaceTheme) private var theme
        @Environment(\.inboxBackdrop) private var backdrop
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: InboxButtonStyle.radius)
            let (hex, opacity) = fill
            let ink = labelInk(fill: hex, opacity: opacity)
            label
                .font(.system(size: compact ? 12 : 13, weight: level == .attention || level == .accent ? .medium : .regular))
                .lineLimit(1)
                .foregroundStyle(ink.title)
                .environment(\.inboxShortcutColor, ink.shortcut)
                .padding(.horizontal, compact ? InboxButtonStyle.compactPadding : InboxButtonStyle.padding)
                .frame(height: compact ? InboxButtonStyle.compactHeight : InboxButtonStyle.height)
                .background(shape.fill(Color(nsColor: NSColor(themeHex: hex)).opacity(opacity)).brightness(pressed ? -0.06 : 0))
                .overlay(shape.strokeBorder(stroke))
                .opacity(enabled ? 1 : 0.4)
                .contentShape(shape)
                .onHover { hovering = $0 }
        }
        private var fill: (String, Double) {
            let over = enabled && (hovering || pressed)
            switch level {
            case .attention: return (theme.color(.attention), over ? 0.30 : 0.22)
            case .accent: return (theme.accent, over ? 0.30 : 0.22)
            // On a light theme a grey fill would look disabled.
            case .secondary: return theme.isLightAppearance ? (over ? theme.surface : theme.background, 1) : (theme.color(.text), over ? 0.14 : 0.08)
            case .quiet: return (theme.color(.text), over ? 0.10 : 0)
            }
        }
        private func labelInk(fill: String, opacity: Double) -> (title: Color, shortcut: Color?) {
            guard theme.adjustsInboxTextContrast else { return (theme.textColor, nil) }
            let composite = WorkspaceTheme.mix(fill, backdrop ?? theme.background, opacity)
            // Pressing darkens the fill. Allow for that on light surfaces before choosing ink.
            let background = pressed && theme.isLightAppearance ? WorkspaceTheme.mix(composite, "000000", 0.90) : composite
            let title = theme.inboxReadableInk(theme.color(.text), over: background)
            let quiet = WorkspaceTheme.mix(title, background, 0.7)
            let shortcut = theme.inboxReadableInk(quiet, over: background)
            return (Color(nsColor: NSColor(themeHex: title)), Color(nsColor: NSColor(themeHex: shortcut)))
        }
        private var stroke: Color {
            switch level {
            case .attention: return theme.attentionColor.opacity(0.5)
            case .accent: return theme.accentColor.opacity(0.5)
            case .secondary: return theme.textColor.opacity(theme.isLightAppearance ? 0.2 : 0.10)
            case .quiet: return .clear
            }
        }
    }
}

/// A button's content: icon, title and its shortcut, quieter and smaller, at the trailing edge
/// when the button fills a column.
struct InboxButtonLabel: View {
    let title: String
    var symbol: String? = nil
    var key: String? = nil
    var trailingSymbol: String? = nil
    var fills = false
    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 12)).frame(width: 15) }
            // Never cut off: of two sharing a row, the longer one gets more of it.
            Text(title).fixedSize()
            if fills { Spacer(minLength: 4) }
            if let key { InboxShortcut(key: key).accessibilityHidden(true) }
            if let trailingSymbol { Image(systemName: trailingSymbol).font(.system(size: 10, weight: .semibold)).opacity(0.8) }
        }
    }
}

/// A button's key hint; nothing when its action has no shortcut.
private struct InboxShortcut: View {
    let key: String?
    @Environment(\.inboxShortcutColor) private var ink
    var body: some View {
        if let key, let ink {
            Text(key).font(.system(size: 11)).foregroundStyle(ink)
        } else if let key {
            Text(key).font(.system(size: 11)).opacity(0.7)
        }
    }
}

@MainActor enum InboxLabels {
    /// "Done"; for a review "Approve: Done", or the one on the page when its request links more.
    static func done(_ item: InboxItem) -> String {
        item.hasSeveralReviews ? "Approve this one" : item.isReview ? "Approve: Done" : "Done"
    }
    static func doneHelp(_ item: InboxItem, _ session: InboxSession?) -> String {
        if let approval = session?.approval(item) {
            return "Approves the review on the page\(Shortcuts.hint(.completeReplyTarget)), and stays. The request is marked done when you've approved all \(approval.total)" + (approval.approved > 0 ? " (\(approval.approved) so far)." : ".")
        }
        return item.isReview ? "Approve\(Shortcuts.hint(.completeReplyTarget)): marks the review request done. Comments you sent went to the lead." : "Mark it done\(Shortcuts.hint(.completeReplyTarget)); Undo for a few seconds"
    }
    /// Why a request with several reviews has no Approve now.
    static func approveHint(_ item: InboxItem, _ session: InboxSession?) -> String? {
        guard item.hasSeveralReviews, let session, !session.canDone, let approval = session.approval(item) else { return nil }
        guard session.isOpen(item) else { return nil }
        if session.viewedReview(item) != nil { return "You approved this one. Choose another from the list." }
        return approval.approved == 0 ? "Choose a review from the list to read and approve it." : "Choose a review from the list. The request is done when all are approved."
    }
    static func undoTitle(_ done: InboxSession.PendingDone, name: String?) -> String {
        if !done.completes, let name { return "Approved: " + name }
        return (done.guideID == nil ? "Done: " : "Approved: ") + GoalMentionHosts.shared.plain(done.action, on: RemoteHosts.shared.host(forGoal: done.goalID))
    }
    /// Exit's tooltip: how to leave, and what the sidebar's shortcut does to the card.
    static func exitHelp(_ sidebar: String) -> String {
        "Back to the sidebar (" + (Shortcuts.keys(.inboxToggle).map { $0 + " or " } ?? "") + "Esc)." + (Shortcuts.keys(.toggleSidebar).map { " \($0) \(sidebar)." } ?? "")
    }
    /// Going on parks this review until its lead acts.
    static func parks(_ item: InboxItem?, _ session: InboxSession?) -> Bool {
        guard let item, let session else { return false }
        return session.currentOutcome == nil && session.waitsForLead(item)
    }
    static func nextHelp(_ item: InboxItem?, _ session: InboxSession?) -> String {
        if parks(item, session) {
            return "Wait for the lead, and the next thing that needs you\(Shortcuts.hint(.inboxNextGoal)). \(item?.hasSeveralReviews == true ? "The request" : "The review") comes back when the lead answers or stops."
        }
        return session?.currentOutcome != nil || item == nil ? Shortcuts.help("The next goal that needs you", .inboxNextGoal) : "The next goal that needs you\(Shortcuts.hint(.inboxNextGoal)); this one stays in the queue until you've answered everything it asks"
    }
    static var previousHelp: String { "Back to what you looked at before\(Shortcuts.hint(.inboxPreviousGoal)); nothing changes about this one" }
}

/// What handles the request: Done (or Approve) and Reply. The bar also includes Snooze.
struct InboxHandling: View {
    @ObservedObject var inbox: InboxController
    let item: InboxItem
    let reply: (InboxItem) -> Void
    var compact = false
    private var goal: (id: String, host: any WorkspaceHost)? {
        inboxSnoozeTarget(inbox, item)
    }
    private var canReply: Bool { if case .action = item.kind { return true }; return false }
    var isEmpty: Bool { !inbox.canDone && !canReply }

    var body: some View {
        if compact {
            HStack(spacing: 6) {
                if let goal { InboxSnooze(inbox: inbox, host: goal.host, goalID: goal.id, compact: true) }
                replyButton()
                done()
            }
        } else {
            VStack(spacing: 6) { done(fills: true); replyButton(fills: true) }
        }
    }
    @ViewBuilder private func done(fills: Bool = false) -> some View {
        if inbox.canDone {
            Button { inbox.done() } label: { InboxButtonLabel(title: InboxLabels.done(item), symbol: "checkmark", key: Shortcuts.keys(.completeReplyTarget), fills: fills).frame(maxWidth: fills ? .infinity : nil) }
                .buttonStyle(InboxButtonStyle(level: .attention, compact: compact))
                .help(InboxLabels.doneHelp(item, inbox.session)).accessibilityIdentifier("inbox-done")
        }
    }
    @ViewBuilder private func replyButton(fills: Bool = false) -> some View {
        if canReply {
            Button { reply(item) } label: { InboxButtonLabel(title: "Reply", symbol: "arrowshape.turn.up.left", fills: fills).frame(maxWidth: fills ? .infinity : nil) }
                .buttonStyle(InboxButtonStyle(compact: compact))
                .help("Answer it in the discussion").accessibilityIdentifier("inbox-reply")
        }
    }
}

@MainActor private func inboxSnoozeTarget(_ inbox: InboxController, _ item: InboxItem) -> (id: String, host: any WorkspaceHost)? {
    guard let id = item.goalID, let host = inbox.host(item), host.view.goal(id)?.status == "active" else { return nil }
    return (id, host)
}

/// Below the request cards: list shortcuts and the menu for snoozing the whole goal.
struct InboxGoalControls: View {
    @ObservedObject var inbox: InboxController
    let item: InboxItem
    var grouped = false
    var showsSnooze = true
    @Environment(\.workspaceTheme) private var theme

    private var shortcut: String? {
        let choices = inbox.choices(item)
        if grouped {
            return (Shortcuts.keys(.focusSidebar).map { $0 + " · " } ?? "") + "↑ ↓ · ↩" + (choices.map { " · 1–\(min($0.options.count, 9))" } ?? "")
        }
        guard showsSnooze, let choices, !choices.allowsSeveral else { return nil }
        return (Shortcuts.keys(.focusSidebar).map { $0 + " · " } ?? "") + "1–\(min(choices.options.count, 9))"
    }

    var body: some View {
        let target = showsSnooze ? inboxSnoozeTarget(inbox, item) : nil
        if shortcut != nil || target != nil {
            HStack(spacing: 6) {
                if let shortcut {
                    Text(shortcut).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: theme.color(.sidebar))).lineLimit(1)
                        .help((Shortcuts.keys(.focusSidebar) ?? "Go → Sidebar") + (grouped ? " puts the keyboard in this list; the arrows move, Return opens" : " puts the keyboard on this card; then a number answers"))
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                if let target {
                    InboxSnooze(inbox: inbox, host: target.host, goalID: target.id, title: "Snooze goal", compact: true).fixedSize()
                }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-goal-controls")
        }
    }
}

/// Snoozes the item's goal, with everything that waits on it.
struct InboxSnooze: View {
    let inbox: InboxController
    let host: any WorkspaceHost
    let goalID: String
    var title = "Snooze"
    var compact = false
    var body: some View {
        Menu { SnoozeMenuItems(model: host, goalID: goalID, inbox: inbox) } label: {
            InboxButtonLabel(title: title, symbol: "clock", trailingSymbol: "chevron.down")
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(InboxButtonStyle(level: compact ? .quiet : .secondary, compact: compact))
        .help("Snoozes the goal with everything that waits on it" + (Shortcuts.keys(.inboxSnooze).map { " (\($0) for another time)" } ?? "")).accessibilityIdentifier("inbox-snooze")
    }
}

/// Where in the queue: back to what was looked at, and on. Separate from what handles the item.
struct InboxNavigation: View {
    /// Across the column, or an arrow and Next in the bar.
    enum Shape { case column, bar }
    @ObservedObject var inbox: InboxController
    let shape: Shape
    /// Going on is what's left to do: it's the button with a color.
    var prominent = false
    private var compact: Bool { shape == .bar }

    private var canGoOn: Bool { inbox.current != nil || (inbox.session?.waitingCount ?? 0) > 0 }
    private var parks: Bool { InboxLabels.parks(inbox.current, inbox.session) }
    var body: some View {
        // Away from the item there's one way: back to it (#388).
        if inbox.isPaused {
            if compact { back(title: "Back to the Inbox item", key: true) }
            else {
                ViewThatFits(in: .horizontal) { back(title: "Back to the Inbox item", key: true); back(title: "Back to the item", key: false) }
            }
        } else { moves }
    }
    private func back(title: String, key: Bool) -> some View {
        Button { inbox.resume() } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .semibold))
                Text(title).fixedSize()
                if !compact { Spacer(minLength: 2) }
                if key { InboxShortcut(key: Shortcuts.keys(.inboxNextGoal)).fixedSize() }
            }.frame(maxWidth: compact ? nil : .infinity)
        }
        .buttonStyle(InboxButtonStyle(level: .accent, compact: compact))
        .help("Back to the item that was paused\(Shortcuts.hint(.inboxNextGoal)); it isn't passed over").accessibilityLabel("Back to the Inbox item").accessibilityIdentifier("inbox-back")
    }
    @ViewBuilder private var moves: some View {
        switch shape {
        case .column:
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { previous(title: "Previous", key: true, fills: true); next(title: nextTitle, key: true, fills: true) }
                HStack(spacing: 6) { previous(title: "Previous", key: false, fills: !parks); next(title: nextTitle, key: false, fills: true) }
                HStack(spacing: 6) { previous(title: nil, key: false, fills: false); next(title: nextTitle, key: false, fills: true) }
                HStack(spacing: 6) { previous(title: nil, key: false, fills: false); next(title: parks ? "Wait & next" : "Next", key: false, fills: true) }
            }
        case .bar:
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { previous(title: nil, key: false, fills: false); next(title: nextTitle, key: false, fills: false) }
                HStack(spacing: 4) { previous(title: nil, key: false, fills: false); next(title: parks ? "Wait & next" : "Next", key: false, fills: false) }
                HStack(spacing: 4) { previous(title: nil, key: false, fills: false); next(title: parks ? "Wait" : nil, key: false, fills: false) }
            }
        }
    }
    private var nextTitle: String { parks ? "Wait for the lead & next" : "Next goal" }
    private func previous(title: String?, key: Bool, fills: Bool) -> some View {
        Button { inbox.previous() } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                if let title { Text(title).fixedSize() }
                if fills { Spacer(minLength: 2) }
                if key { InboxShortcut(key: Shortcuts.keys(.inboxPreviousGoal)).fixedSize() }
            }.frame(maxWidth: fills ? .infinity : nil)
        }
        .buttonStyle(InboxButtonStyle(level: .secondary, compact: compact)).disabled(!inbox.canGoBack)
        .help(InboxLabels.previousHelp).accessibilityLabel("Previous").accessibilityIdentifier("inbox-previous")
    }
    private func next(title: String?, key: Bool, fills: Bool) -> some View {
        Button { inbox.next() } label: {
            HStack(spacing: 5) {
                if key { InboxShortcut(key: Shortcuts.keys(.inboxNextGoal)).fixedSize() }
                if fills { Spacer(minLength: 2) }
                if let title { Text(title).fixedSize() }
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }.frame(maxWidth: fills ? .infinity : nil)
        }
        .buttonStyle(InboxButtonStyle(level: prominent ? .accent : .secondary, compact: compact)).disabled(!canGoOn)
        .help(InboxLabels.nextHelp(inbox.current, inbox.session)).accessibilityLabel(nextTitle).accessibilityIdentifier("inbox-next")
    }
}
