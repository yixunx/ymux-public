import SwiftUI
import YmuxCore
import YmuxCanvas

private struct InboxHiddenKey: EnvironmentKey { static let defaultValue: InboxHidden? = nil }
extension EnvironmentValues {
    /// The requests Inbox mode shows in its card, whose own rows the goal page leaves out (#376, #399).
    var inboxHidden: InboxHidden? {
        get { self[InboxHiddenKey.self] }
        set { self[InboxHiddenKey.self] = newValue }
    }
}

/// The Inbox sidebar column shows the current goal's requests and navigation through the queue.
struct InboxRail: View {
    @LiveModel var model: any WorkspaceHost
    @ObservedObject var inbox: InboxController
    let workspace: WorkspaceWindow
    /// What the window shows (a review with its goal), for when it isn't the current item.
    let pageTitle: (title: String, goal: String?)
    /// Whether it shows the current item's review page.
    let onReview: (InboxItem) -> Bool
    let open: (InboxItem) -> Void
    /// Opens one of the reviews its request links.
    let openReview: (InboxItem, String) -> Void
    let showDiscussion: (InboxItem) -> Void
    let reply: (InboxItem) -> Void
    let exit: () -> Void
    let scopes: [InboxSession.Scope]
    let selectScope: (String) -> Void
    /// What the agent panel shows, and the way to show the goal manager there (#398).
    var panelMode = AgentPanelMode.agent
    var showGoalManager: () -> Void = {}
    var newGoal: () -> Void = {}
    var openGoal: (String) -> Void = { _ in }
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    InboxHeading(scope: inbox.session?.scope, scopes: scopes, selectScope: selectScope)
                    Spacer()
                    Button(action: exit) { Text("Exit") }.buttonStyle(InboxButtonStyle(level: .quiet, compact: true))
                        .padding(.trailing, -InboxButtonStyle.compactPadding)  // its text ends where the column does
                        .help(InboxLabels.exitHelp("collapses this to a bar"))
                }
                if let progress = inbox.session?.progress { InboxProgress(position: progress.position, total: progress.total) }
                if let done = inbox.session?.pending { InboxUndo(done: done, name: inbox.reviewName(done), undo: inbox.undo) }
            }
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 10)
            if let item = inbox.session?.current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if inbox.session?.keptFromLastVisit == true, !inbox.isPaused { InboxKeptLine(inbox: inbox) }
                        if inbox.isPaused { paused(item) } else {
                            card(item)
                            InboxElsewhere(panelMode: panelMode, showGoalManager: showGoalManager, newGoal: newGoal,
                                           created: inbox.created.flatMap { $0.itemID == item.id ? $0 : nil }, openGoal: openGoal)
                        }
                    }.padding(.horizontal, 12).padding(.bottom, 12)
                }
            } else { empty.padding(.horizontal, 12) }
            Spacer(minLength: 0)
            Divider()
            InboxNavigation(inbox: inbox, shape: .column, prominent: goingOnIsNext).padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.sidebarColor)
        .environment(\.inboxBackdrop, theme.color(.sidebar))
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-rail")
    }
    /// The item is handled, or the window is empty with things waiting: only going on is left.
    private var goingOnIsNext: Bool {
        guard let session = inbox.session else { return false }
        return session.current == nil ? session.waitingCount > 0 : session.currentOutcome != nil
    }
    // MARK: The current item

    @ViewBuilder private func card(_ item: InboxItem) -> some View {
        let rows = inbox.rows
        let goalID = inbox.goalID(for: item)
        VStack(alignment: .leading, spacing: 8) {
            if goalID != nil || rows.count > 1 {
                goalHeading(item, goalID: goalID, rows: rows)
            }
            if rows.count > 1 {
                InboxGoalCard(inbox: inbox, item: item, rows: rows, reply: reply, content: { content($0, over: $1) }, outcome: { outcomeNote($0, background: $1) },
                              openReview: { openReview(item, $0) }, showDiscussion: { showDiscussion(item) }, reviewOutline: $reviewOutline)
                    .id(inbox.session?.groupKey(item))
            } else {
                singleCard(item, showsWaiting: goalID == nil)
                InboxGoalControls(inbox: inbox, item: item, showsSnooze: inbox.session?.currentOutcome == nil && !inbox.isAway)
            }
            if let item = inbox.session?.whereYouWere {
                strip(Text("Next: ") + Text(inbox.title(item)).fontWeight(.medium) + Text(", where you were"), goal(of: item)).accessibilityIdentifier("inbox-where-you-were")
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-card")
    }

    private func goalHeading(_ item: InboxItem, goalID: String?, rows: [InboxSession.Row]) -> some View {
        let host = inbox.host(item)
        let title = goalID.flatMap { id in host?.view.goal(id)?.title }
        let handled = inbox.session?.groupProgress?.done ?? 0
        let waiting = rows.filter { $0.state == .open || $0.state == .waitsForLead }.map(\.item.date).min()
        let noun = goalID == nil ? "questions" : rows.count == 1 ? "request" : "requests"
        let sidebar: String = theme.color(.sidebar)
        return VStack(alignment: .leading, spacing: 3) {
            if let title { Text(title).font(.headline).lineLimit(1).help(title).accessibilityAddTraits(.isHeader) }
            HStack(spacing: 6) {
                Text(handled > 0 ? "Goal · \(handled) of \(rows.count) done" : "Goal · \(rows.count) \(noun)")
                    .font(.caption.weight(.semibold)).textCase(.uppercase).lineLimit(1).fixedSize()
                if let remote = host as? RemoteHost { RemoteHostMark(host: remote, size: 9) }
                Spacer(minLength: 0)
                if let waiting { waitingLabel(waiting, background: sidebar) }
            }
            .foregroundStyle(theme.inboxInk(.secondaryText, over: sidebar))
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-goal-heading")
    }

    private func singleCard(_ item: InboxItem, showsWaiting: Bool) -> some View {
        let outcome = inbox.session?.currentOutcome
        let handling = InboxHandling(inbox: inbox, item: item, reply: reply)
        let hint = outcome == nil ? InboxLabels.approveHint(item, inbox.session) : nil
        let surface = InboxRequestSurface(theme: theme, handled: outcome != nil, focused: choicesFocused)
        return VStack(alignment: .leading, spacing: 8) {
            kindLine(item, background: surface.backdrop, showsWaiting: showsWaiting)
            content(item, over: outcome != nil)
            if let hint {
                Text(hint).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: surface.backdrop)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("inbox-approve-hint")
            }
            if let outcome { outcomeNote(outcome, background: surface.backdrop) }
            else if !handling.isEmpty, !inbox.isAway { handling.padding(.top, 4) }
        }
        .padding(12)
        .modifier(surface)
        .background {
            // ⌘1, then 1–9: the request's answers (#400).
            if outcome == nil, inbox.choices(item) != nil {
                InboxListKeys(request: inbox.choicesFocusRequest, focused: { choicesFocused = $0 }, move: { _ in }, open: {}, digit: { inbox.answer(number: $0) })
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-goal-row-open")
    }
    // MARK: Paused (#388)

    /// The window shows something else: no button here acts on the item, only the way back to it.
    private func paused(_ item: InboxItem) -> some View {
        let sidebar: String = theme.color(.sidebar), tint: String = theme.color(.secondaryText), opacity = Self.handledCardOpacity
        let tintColor = Color(nsColor: NSColor(themeHex: tint)), background = WorkspaceTheme.mix(tint, sidebar, opacity.fill)
        let ink = theme.inboxInk(.secondaryText, over: background), pageItem = inbox.session?.pageItem
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Label("You're looking at", systemImage: "eye").font(.caption.weight(.semibold)).textCase(.uppercase).foregroundStyle(ink)
                if let goal = pageTitle.goal { Text(goal).font(.callout).foregroundStyle(ink).lineLimit(2) }
                Text(pageTitle.title).font(.title3.weight(.medium)).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                if let pageItem {
                    Text("It needs you: " + inbox.title(pageItem)).font(.callout).foregroundStyle(ink).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    Button(action: inbox.handlePageItem) { InboxButtonLabel(title: "Handle this goal", symbol: "arrow.right.circle", fills: true).frame(maxWidth: .infinity) }
                        .buttonStyle(InboxButtonStyle()).padding(.top, 4)
                        .help("Makes its goal the Inbox item; the paused one is next").accessibilityIdentifier("inbox-handle-page")
                } else if inbox.session?.page?.goalID != nil {
                    Text("Nothing here waits for you.").font(.callout).foregroundStyle(ink)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(tintColor.opacity(opacity.fill)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(tintColor.opacity(opacity.border)))
            .environment(\.inboxBackdrop, background)
            strip(Text("Paused: ") + Text(inbox.title(item)).fontWeight(.medium), [goal(of: item), inbox.session?.currentOutcome?.label].compactMap { $0 }.joined(separator: " · "))
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-paused")
    }
    /// Another item, in a line under the card, with its goal (and what became of it).
    private func strip(_ text: Text, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            text.font(.callout).lineLimit(4)
            if let detail, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: theme.color(.sidebar))).lineLimit(2) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.textColor.opacity(0.18)))
        .accessibilityElement(children: .combine)
    }
    /// Keep the original quiet tint after the user handles the request.
    private static let handledCardOpacity = (fill: 0.07, border: 0.25)
    @ViewBuilder private func kindLine(_ item: InboxItem, background: String, showsWaiting: Bool) -> some View {
        HStack(spacing: 6) {
            let (symbol, text) = kind(item)
            Image(systemName: symbol).font(.caption)
            Text(text).font(.caption.weight(.semibold)).textCase(.uppercase).lineLimit(1).fixedSize()
            Spacer(minLength: 0)
            if showsWaiting, inbox.session?.currentOutcome == nil { waitingLabel(item.date, background: background) }
        }.foregroundStyle(theme.inboxInk(inbox.session?.currentOutcome == nil ? .attention : .secondaryText, over: background))
    }
    private func waitingLabel(_ date: Date, background: String) -> some View {
        TimelineView(.everyMinute) { context in
            let wait = Coordinator.shortWait(context.date.timeIntervalSince(date))
            ViewThatFits(in: .horizontal) { Text("waiting " + wait); Text(wait); Text("") }
                .lineLimit(1).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: background)).help("Waiting " + wait).accessibilityLabel("Waiting " + wait)
        }
    }
    private func kind(_ item: InboxItem) -> (String, String) {
        switch item.kind {
        case .action: return ("circle", "Action")
        case .attention:
            return inbox.agentRequest(item)?.title == "Approval needed" ? ("checkmark.shield", "Approval") : ("bubble.left.and.exclamationmark.bubble.right", "Question")
        case .localTask: return ("desktopcomputer", "Local task")
        case .review: return ("doc.text.magnifyingglass", "Review")
        case .reviews: return ("doc.text.magnifyingglass", "Reviews")
        case .problem: return ("exclamationmark.triangle", "Background problem")
        }
    }
    private func goal(of item: InboxItem) -> String? {
        guard let id = item.goalID, let host = inbox.host(item) else { return nil }
        return host.view.goal(id)?.title
    }

    @ViewBuilder private func content(_ item: InboxItem, over: Bool) -> some View {
        Group { switch item.kind {
        case .action(let goalID, let action):
            InboxActionText(host: inbox.host(item) ?? model, goalID: goalID, action: action, over: over)
            if !over, !inbox.isAway, item.id == inbox.current?.id, let choices = inbox.choices(item) {
                ActionChoicesView(choices: choices, answer: { inbox.answer($0, for: item) }, digits: true)
                    .id(item.id)
            }
            if !over, !inbox.isAway, item.id == inbox.current?.id, let host = inbox.host(item), let denied = inbox.deniedCall(item) {
                DeniedCallView(model: host, goalID: goalID, request: denied, decline: { inbox.answer($0, for: item) }).id(item.id)
            }
        case .attention(let sessionID, let attentionID):
            if let host = inbox.host(item), let request = host.view.attention.first(where: { $0.id == attentionID }) {
                // A card says whose it is.
                if request.card == nil { Text(host.view.session(sessionID).map { host.view.agentName($0) } ?? "An agent").font(.callout.weight(.medium)) }
                AttentionView(model: host, request: request).disabled(over)
            } else { Text("This question was answered.").foregroundStyle(theme.secondaryTextColor) }
        case .localTask(let goalID, let taskID): InboxLocalTask(goalID: goalID, taskID: taskID, host: inbox.host(item) as? RemoteHost).disabled(over)
        case .problem(let goalID, let key): InboxProblem(host: inbox.host(item) ?? model, goalID: goalID, key: key).disabled(over)
        case .review(let goalID, let guideID, let request): InboxReview(host: inbox.host(item) ?? model, goalID: goalID, guideID: guideID, request: request, over: over, onReview: onReview(item),
                                                                      showReview: { open(item) }, showDiscussion: { showDiscussion(item) })
        case .reviews(let goalID, let request): InboxReviewList(inbox: inbox, host: inbox.host(item) ?? model, item: item, goalID: goalID, request: request, over: over,
                                                                openReview: { openReview(item, $0) }, showDiscussion: { showDiscussion(item) }, outline: inbox.isGrouped ? .some(reviewOutline) : .none)
        } }.opacity(over ? 0.7 : 1)
    }

    // MARK: After it's handled

    private func outcomeNote(_ outcome: InboxSession.Outcome, background: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: symbol(outcome)).foregroundStyle(outcome == .closed || outcome == .snoozed ? theme.secondaryTextColor : theme.successColor)
                Text(note(outcome)).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text(inbox.session?.currentIsFinished == true ? "Going on…" : "Stay and read, or go on" + (Shortcuts.keys(.inboxNextGoal).map { " with \($0)." } ?? ".")).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: background)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-outcome")
    }
    private func symbol(_ outcome: InboxSession.Outcome) -> String {
        switch outcome {
        case .dismissed: return "xmark.circle"
        case .replied: return "arrowshape.turn.up.left"
        case .parked: return "paperplane"
        case .snoozed: return "clock"
        case .closed: return "minus.circle"
        case .done, .answered, .read, .goalDone: return "checkmark.circle"
        }
    }
    private func note(_ outcome: InboxSession.Outcome) -> String {
        switch outcome {
        case .dismissed: return "Dismissed."
        case .replied: return "Replied. The lead is on it; if it needs more from you, it asks again here."
        case .parked: return "Comments sent. This waits for the lead and comes back when it answers or saves a new version."
        case .done: return "Done."
        case .answered: return "Answered."
        case .snoozed: return "Snoozed."
        case .read: return "Read."
        case .goalDone: return "You marked its goal done."
        case .closed: return "This isn't open any more."
        }
    }

    /// Which review of the expanded request the goal list's keyboard is on (#399).
    @State private var reviewOutline: String? = nil
    /// The keyboard is on the answers of a request alone on its card (⌘1, #400).
    @State private var choicesFocused = false
    private var empty: some View {
        let handled = inbox.session?.handledItems ?? [], waiting = inbox.session?.waitingCount ?? 0
        // By goal (#399): each goal once, with what became of its requests.
        let byGoal: [(key: String, entries: [(item: InboxItem, outcome: InboxSession.Outcome)])] = handled.reduce(into: []) { groups, entry in
            let key = inbox.session?.groupKey(entry.item) ?? entry.item.id
            if let index = groups.firstIndex(where: { $0.key == key }) { groups[index].entries.append(entry) } else { groups.append((key, [entry])) }
        }
        return VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 4) {
                Image(systemName: "checkmark.circle").font(.system(size: 40)).foregroundStyle(theme.successColor)
                Text(waiting > 0 ? "\(waiting) more goal\(waiting == 1 ? "" : "s") for you" : "All caught up").font(.headline)
                Text(handled.isEmpty ? (inbox.session?.scope == nil ? "Nothing needs you now." : "Nothing in this group needs you now.") : "\(byGoal.count) handled in this session.")
                    .font(.callout).foregroundStyle(theme.secondaryTextColor).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity).padding(.top, 20)
            if !handled.isEmpty {
                ForEach(byGoal, id: \.key) { group in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(goal(of: group.entries[0].item) ?? kind(group.entries[0].item).1).font(.callout.weight(.medium)).lineLimit(2)
                        Text(group.entries.map(\.outcome.label).joined(separator: " · ")).font(.caption).foregroundStyle(theme.secondaryTextColor)
                    }
                }
            }
            Text(inbox.session?.scope == nil ? "New requests show up here as they arrive." : "New requests from this group show up here.")
                .font(.caption).foregroundStyle(theme.secondaryTextColor)
        }
    }
}

/// The surface of one request. The goal header and controls use the sidebar background.
struct InboxRequestSurface: ViewModifier {
    let theme: WorkspaceTheme
    var handled = false
    var focused = false

    private var sidebar: String { theme.color(.sidebar) }
    private var tint: String { theme.color(handled ? .secondaryText : .attention) }
    private var opacity: (fill: Double, border: Double) {
        handled ? (0.07, 0.25) : theme.attentionPanelOpacity(over: sidebar)
    }
    var backdrop: String { WorkspaceTheme.mix(tint, sidebar, opacity.fill) }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        let color = Color(nsColor: NSColor(themeHex: tint))
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(color.opacity(opacity.fill)))
            .overlay(shape.strokeBorder(focused ? theme.focusColor : color.opacity(opacity.border), lineWidth: focused ? 2 : 1).allowsHitTesting(false))
            .environment(\.inboxBackdrop, backdrop)
    }
}

/// Below the card, apart from it (#398): what you can do about the item without leaving it, in
/// the agent panel beside the page. Quieter than the card, which stays the one place for the item.
struct InboxElsewhere: View {
    let panelMode: AgentPanelMode
    let showGoalManager: () -> Void
    let newGoal: () -> Void
    /// A goal made from here, while this item is current.
    let created: InboxController.Created?
    let openGoal: (String) -> Void
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: newGoal) { InboxButtonLabel(title: "New goal", symbol: "square.and.pencil", key: Shortcuts.keys(.inboxNewGoal), fills: true) }
                .buttonStyle(InboxButtonStyle(level: panelMode == .newGoal ? .accent : .secondary))
                .help("Write a new goal in the panel, beside this item; it's a side goal of the item's goal unless you take that off\(Shortcuts.hint(.inboxNewGoal))").accessibilityIdentifier("inbox-new-goal")
            // Tinted while it's what the panel shows.
            Button(action: showGoalManager) { InboxButtonLabel(title: "Goal manager", symbol: "sparkles", key: Shortcuts.keys(.showManager), fills: true) }
                .buttonStyle(InboxButtonStyle(level: panelMode == .goalManager ? .accent : .secondary))
                .help("Talk to the goal manager in the panel, beside this item\(Shortcuts.hint(.showManager))").accessibilityIdentifier("inbox-goal-manager")
            if let created {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.successColor).font(.caption)
                    VStack(alignment: .leading, spacing: 2) {
                        (Text(created.side ? "Side goal created: " : "Goal created: ") + Text(created.title).fontWeight(.medium))
                            .font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        if created.side { Text("Both discussions link to each other.").font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: theme.color(.sidebar))) }
                    }
                    Spacer(minLength: 4)
                    Button("Open") { openGoal(created.goalID) }.buttonStyle(InboxButtonStyle(level: .quiet, compact: true)).fixedSize()
                        .keyboardShortcut(Shortcuts.button(.openCreatedGoal))
                        .help("Open the new goal\(Shortcuts.hint(.openCreatedGoal)); this item waits, and \(Shortcuts.keys(.inboxNextGoal) ?? "Back to the Inbox item") comes back to it").accessibilityIdentifier("inbox-open-created")
                }
                .padding(.top, 4).padding(.horizontal, 2)
                .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-created")
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.textColor.opacity(0.14)))
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-elsewhere")
    }
}

/// Inbox mode came back where the user had left it (#398), with a way to start from the top.
struct InboxKeptLine: View {
    @ObservedObject var inbox: InboxController
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let later = inbox.session?.passedOverCount ?? 0
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.uturn.backward").font(.caption).foregroundStyle(theme.secondaryTextColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Where you left off").font(.callout)
                if later > 0 { Text("\(later) passed over come\(later == 1 ? "s" : "") later").font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: theme.color(.sidebar))) }
            }
            Spacer(minLength: 4)
            Button("Start over", action: inbox.startOver).buttonStyle(InboxButtonStyle(level: .quiet, compact: true)).fixedSize()
                .help("Start from the first item, as if you hadn't been here").accessibilityIdentifier("inbox-start-over")
        }
        .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.textColor.opacity(0.18)))
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-kept")
    }
}

/// A Done (or an approval) that can still be taken back, above the next item.
struct InboxUndo: View {
    let done: InboxSession.PendingDone
    /// The name of the review it approves, for one of several.
    let name: String?
    let undo: () -> Void
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle").foregroundStyle(theme.successColor)
            Text(InboxLabels.undoTitle(done, name: name)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            Button("Undo", action: undo).buttonStyle(InboxButtonStyle(compact: true)).accessibilityIdentifier("inbox-undo-button")
        }
        .font(.callout).padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.raisedColor))
        .environment(\.inboxBackdrop, theme.raised)
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-undo")
    }
}

/// "2 of 6" and a thin bar: just a number, no list.
struct InboxProgress: View {
    let position: Int, total: Int
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.textColor.opacity(0.18))
                    Capsule().fill(theme.secondaryTextColor).frame(width: total > 0 ? geometry.size.width * CGFloat(position - 1) / CGFloat(total) : 0)
                }
            }.frame(height: 3)
            Text("Goal \(position) of \(total)").font(.caption).foregroundStyle(theme.secondaryTextColor).fixedSize()
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Goal \(position) of \(total)")
    }
}

struct InboxScopeLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).fixedSize()
        }
        .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct InboxHeading: View {
    let scope: InboxSession.Scope?
    let scopes: [InboxSession.Scope]
    let selectScope: (String) -> Void
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let scopeTitle = scope?.title ?? "All goals"
        HStack(spacing: 6) {
            Label("Inbox", systemImage: "tray").font(.headline).fixedSize()
            Menu {
                Picker("Inbox scope", selection: Binding(get: { scope?.id ?? "" }, set: selectScope)) {
                    Text("All goals").tag("")
                    ForEach(InboxSession.Scope.Kind.allCases, id: \.self) { kind in
                        let options = scopes.filter { $0.kind == kind }
                        if !options.isEmpty {
                            Section(kind.rawValue) {
                                ForEach(options) { option in Text(option.title).tag(option.id) }
                            }
                        }
                    }
                }.pickerStyle(.inline)
            } label: {
                InboxScopeLabel(title: scopeTitle)
            }
            // The borderless style moves a separate symbol ahead of the title.
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
            .foregroundStyle(theme.accentColor)
            .help("Inbox scope: " + scopeTitle)
            .accessibilityLabel("Inbox scope: " + scopeTitle)
            .accessibilityIdentifier("inbox-scope-menu")
        }
    }
}

/// Collapsed (⌃⌘S): progress and buttons over the page, which shows its own rows again.
struct InboxBar: View {
    @ObservedObject var inbox: InboxController
    let pageTitle: (title: String, goal: String?)
    let reply: (InboxItem) -> Void
    let openReview: (InboxItem, String) -> Void
    let showDiscussion: (InboxItem) -> Void
    let exit: () -> Void
    let scopes: [InboxSession.Scope]
    let selectScope: (String) -> Void
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let over = inbox.session?.currentOutcome != nil, paused = inbox.isPaused
        HStack(spacing: 12) {
            InboxHeading(scope: inbox.session?.scope, scopes: scopes, selectScope: selectScope)
            HStack(spacing: 8) {
                if let progress = inbox.session?.progress { InboxProgress(position: progress.position, total: progress.total).frame(maxWidth: 150) }
                else { Text((inbox.session?.waitingCount ?? 0) > 0 ? "\(inbox.session?.waitingCount ?? 0) more for you" : "All caught up").foregroundStyle(theme.secondaryTextColor).fixedSize() }
                InboxNavigation(inbox: inbox, shape: .bar, prominent: over).layoutPriority(1)
            }
            if paused, let item = inbox.current {
                Text("Paused: " + inbox.title(item)).font(.callout).foregroundStyle(theme.secondaryTextColor).lineLimit(1).help("You're looking at \(pageTitle.title)").accessibilityIdentifier("inbox-bar-paused")
            } else if let item = inbox.session?.whereYouWere {
                Text("Next: \(inbox.title(item)), where you were").font(.callout).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
            }
            if !paused, let outcome = inbox.session?.currentOutcome { Text(outcome.label).font(.callout).foregroundStyle(theme.secondaryTextColor).lineLimit(1) }
            Spacer(minLength: 0)
            if inbox.session?.keptFromLastVisit == true, !paused {
                Button("Start over", action: inbox.startOver).buttonStyle(InboxButtonStyle(level: .quiet, compact: true))
                    .help("You're where you left off. Start from the first item instead.").fixedSize().accessibilityIdentifier("inbox-start-over")
            }
            if let undo = inbox.session?.pending {
                Button("Undo") { inbox.undo() }.buttonStyle(InboxButtonStyle(compact: true)).help(InboxLabels.undoTitle(undo, name: inbox.reviewName(undo))).fixedSize()
            }
            if paused, inbox.session?.pageItem != nil {
                Button(action: inbox.handlePageItem) { Text("Handle this goal") }.buttonStyle(InboxButtonStyle(compact: true))
                    .help("Makes \(pageTitle.title) the Inbox item; the paused one is next").fixedSize().accessibilityIdentifier("inbox-handle-page")
            }
            if inbox.isGrouped, !paused { InboxRowsMenu(inbox: inbox).fixedSize() }
            if let item = inbox.current, item.hasSeveralReviews, !over, !inbox.isAway { InboxReviewMenu(inbox: inbox, item: item, openReview: openReview, showDiscussion: showDiscussion).fixedSize() }
            if let item = inbox.current, !over, !inbox.isAway { InboxHandling(inbox: inbox, item: item, reply: reply, compact: true).fixedSize() }
            Divider().frame(height: 16)
            Button(action: exit) { Text("Exit") }.buttonStyle(InboxButtonStyle(level: .quiet, compact: true)).help(InboxLabels.exitHelp("brings the card back")).fixedSize()
        }
        .padding(.horizontal, 14).frame(height: 40)
        .background(theme.raisedColor)
        .environment(\.inboxBackdrop, theme.raised)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain).accessibilityIdentifier("inbox-bar")
    }
}

/// An action's text as the Needs-you panel shows it, with its links, and a way to rewrite it.
struct InboxActionText: View {
    @Environment(\.inboxBackdrop) private var backdrop
    @LiveModel var host: any WorkspaceHost
    let goalID: String
    let action: String
    /// Only to read (it's handled, or not there any more).
    var over = false
    @State private var editing = false
    @State private var draft = ""
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        if editing, !over {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Action", text: $draft, axis: .vertical).lineLimit(1...6).textFieldStyle(.roundedBorder).onSubmit(save)
                HStack { Button("Cancel") { editing = false }; Button("Save", action: save) }.controlSize(.small)
                if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor) }
            }
        } else {
            HStack(alignment: .top, spacing: 6) {
                GoalMentionText(action, model: host).font(.title3.weight(.medium)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).tint(theme.inboxInk(.link, over: backdrop))
                    .environment(\.openURL, OpenURLAction { url in
                        if ReviewLinks.open(url) { return .handled }
                        if let safe = LedgerMarkdown.linkURL(url.absoluteString) { LocalLinks.openGoalLink(safe, model: host, goalID: goalID) }
                        return .handled
                    })
                if !over { Button { draft = action; editing = true; error = nil } label: { Image(systemName: "pencil") }.buttonStyle(.borderless)
                    .help("Edit this action without telling the agent").accessibilityLabel("Edit action") }
            }
        }
    }
    private func save() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do { try host.editHumanAction(goalID, action: action, to: text); editing = false } catch { self.error = error.localizedDescription }
    }
}

/// A request from a remote lead for a step on this Mac, with the same choices as its row.
struct InboxLocalTask: View {
    let goalID: String
    let taskID: String
    let host: RemoteHost?
    var body: some View {
        if let host, let runner = RemoteHosts.shared.localTasks, let goal = host.view.goal(goalID),
           let row = runner.shownRows(goal, on: host).first(where: { $0.task.id == taskID }) {
            LocalTaskCard(task: row.task, status: row.status, subgoal: nil, host: host, runner: runner, expanded: .constant(true))
        } else {
            Text("The request isn't here any more.").foregroundStyle(.secondary)
        }
    }
}

/// A background goal's problem and what to do about it, as its panel row shows it.
struct InboxProblem: View {
    @LiveModel var host: any WorkspaceHost
    let goalID: String
    let key: String
    @Environment(\.workspaceTheme) private var theme
    @State private var error: String?
    var body: some View {
        if let goal = host.view.goal(goalID), let problem = goal.backgroundProblems?.first(where: { $0.key == key }) {
            VStack(alignment: .leading, spacing: 8) {
                Text(GoalMentionHosts.shared.titles(in: problem.reason, on: host)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack(spacing: 6) {
                    // Nothing else reaches a lead that isn't connected (#405, #406).
                    if host.view.lostConversationIDs.contains(goal.managerID), let owner = host.view.goalOwner(goal) {
                        if !(host is RemoteHost) {
                            Button("Start New Lead") { AgentActions.startNewLead(host, owner) }
                                .help("Replaces this lead. The goal's discussion, workers and updates stay.")
                        }
                    } else if host.view.leadNeedsTerminal(goal) {
                        Button("Open terminal") { host.ui.openConversation(goal.managerID) }
                        Button("Restart lead") { let id = goalID; host.ui.perform { try await host.restartGoalLead(id) } }
                            .help("Ends the lead agent's process and starts it again on the same conversation. Anything open in its terminal closes. ymux then sends the messages waiting for it.")
                    } else {
                        Button("Ask for an update") { run { try host.requestGoalReview(goalID) } }.disabled(goal.reviewState == "sending")
                    }
                    if problem.canDismiss, host.canDismissBackgroundProblems {
                        Button("Dismiss") { run { try host.dismissBackgroundProblem(goalID, key: key) } }
                    }
                }.controlSize(.small)
                if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor) }
                Text("The goal goes back to Background once this is resolved.").font(.caption).foregroundStyle(theme.secondaryTextColor)
            }
        } else { Text("This problem is resolved.").foregroundStyle(theme.secondaryTextColor) }
    }
    private func run(_ operation: () throws -> Void) { do { try operation(); error = nil } catch { self.error = error.localizedDescription } }
}

/// A review: what it's for, its progress and what it waits for, and the way between it and the discussion.
struct InboxReview: View {
    @Environment(\.inboxBackdrop) private var backdrop
    @LiveModel var host: any WorkspaceHost
    let goalID: String
    let guideID: String
    let request: String?
    var over = false
    /// The window shows the review page, rather than the discussion.
    let onReview: Bool
    let showReview: () -> Void
    let showDiscussion: () -> Void
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        if let goal = host.view.goal(goalID), let guide = goal.reviewGuides?.first(where: { $0.id == guideID }) {
            let steps = host.view.reviewStepsViewed(guide), sent = host.view.reviewCommentsSent(guide)
            VStack(alignment: .leading, spacing: 8) {
                Text(guide.name).font(.title3.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                if let request {
                    InboxActionText(host: host, goalID: goalID, action: request, over: over)
                        .font(.callout)
                } else {
                    Text(waits(goal, guide)).font(.callout).foregroundStyle(theme.inboxInk(.secondaryText, over: backdrop))
                }
                HStack(spacing: 2) {
                    toggle("Review", .showReview, on: onReview, action: showReview)
                    toggle("Discussion", .focusDiscussion, on: !onReview, action: showDiscussion)
                }
                .padding(2).background(RoundedRectangle(cornerRadius: 8).fill(theme.textColor.opacity(0.06)))
                .environment(\.inboxBackdrop, WorkspaceTheme.mix(theme.color(.text), backdrop ?? theme.background, 0.06))
                Text("Viewed \(steps.viewed) of \(steps.total) steps" + (sent > 0 ? " · \(sent) comment\(sent == 1 ? "" : "s") sent" : "") + (asked(guide) > 0 ? " · \(asked(guide)) ask\(asked(guide) == 1 ? "s" : "") you" : ""))
                    .font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: backdrop))
            }
        } else { Text("This review isn't available any more.").foregroundStyle(theme.inboxInk(.secondaryText, over: backdrop)) }
    }
    private func asked(_ guide: ReviewGuide) -> Int { guide.comments.filter { $0.status == .asked }.count }
    private func waits(_ goal: Goal, _ guide: ReviewGuide) -> String {
        let n = asked(guide)
        if n > 0 { return "\(n) thread\(n == 1 ? "" : "s") ask\(n == 1 ? "s" : "") you something." }
        return goal.reviewUnseenAt(guide) != nil ? "The lead replied, or saved a new version, since you looked." : "Nothing here waits for you now. It stays until you go on."
    }
    private func toggle(_ title: String, _ shortcut: ShortcutAction, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) { InboxButtonLabel(title: title, key: Shortcuts.keys(shortcut)); InboxButtonLabel(title: title) }.frame(maxWidth: .infinity)
        }
        .buttonStyle(InboxButtonStyle(level: on ? .secondary : .quiet, compact: true))
        .accessibilityAddTraits(on ? .isSelected : []).help(Shortcuts.help(title, shortcut))
    }
}

/// A request that links several reviews (#389): its text, and the reviews to choose from. The order
/// is the goal's; nothing is chosen for the user.
struct InboxReviewList: View {
    @ObservedObject var inbox: InboxController
    @LiveModel var host: any WorkspaceHost
    let item: InboxItem
    let goalID: String
    let request: String
    var over = false
    let openReview: (String) -> Void
    let showDiscussion: () -> Void
    /// In a card that lists the goal's requests (#399), the goal's list has the keyboard: the row it's on.
    var outline: String?? = nil
    @Environment(\.inboxBackdrop) private var backdrop
    @Environment(\.workspaceTheme) private var theme
    /// The list is one stop for the keyboard; the arrows move between its rows (a review's ID, or the discussion's).
    @State private var focused = false
    @State private var cursor: String?
    private static let discussion = "discussion"
    var body: some View {
        let session = inbox.session, rows = host.view.inboxReviewRows(item), viewed = session?.viewedReview(item)
        let open = host.view.inboxActionIsOpen(item, action: request)
        let ink = theme.inboxInk(.secondaryText, over: backdrop)
        VStack(alignment: .leading, spacing: 8) {
            InboxActionText(host: host, goalID: goalID, action: request, over: over || !open)
            if !open, !over {
                Text("The lead took this request back. You can read its reviews until you go on.").font(.caption).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("Reviews").font(.caption.weight(.semibold))
                    if let approval = session?.approval(item), open { Text("· \(approval.approved) of \(approval.total) approved").font(.caption) }
                }.foregroundStyle(ink).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                VStack(spacing: 1) {
                    row(Self.discussion, name: "Discussion", detail: nil, symbol: "text.bubble", on: viewed == nil && session?.page?.reviewGuideID == nil, key: Shortcuts.keys(.focusDiscussion),
                        label: "Discussion") { showDiscussion() }
                    ForEach(rows) { review in
                        let approved = session?.isApproved(item, review.id) ?? false, detail = review.detail(approved: approved)
                        row(review.id, name: review.name, detail: detail, symbol: approved ? "checkmark.circle.fill" : review.waitsForLead ? "ellipsis.circle" : "circle", approved: approved,
                            on: viewed == review.id, key: nil, label: review.name + ", " + detail) { openReview(review.id) }
                    }
                }
                .accessibilityElement(children: .contain).accessibilityLabel("Reviews").accessibilityIdentifier("inbox-reviews")
                .background { if outline == nil {
                    InboxListKeys(request: inbox.listFocusRequest, focused: { focused = $0; if $0 { cursor = viewed ?? rows.first?.id } }, move: { step in
                        let all = [Self.discussion] + rows.map(\.id), index = cursor.flatMap(all.firstIndex(of:)) ?? 0
                        cursor = all[min(max(index + step, 0), all.count - 1)]
                    }, open: {
                        guard let cursor else { return }
                        if cursor == Self.discussion { showDiscussion() } else { openReview(cursor) }
                    })
                } }
            }
        }
    }
    private func row(_ id: String, name: String, detail: String?, symbol: String, approved: Bool = false, on: Bool, key: String?, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12)).frame(width: 15).foregroundStyle(approved ? theme.successColor : theme.inboxInk(.secondaryText, over: backdrop))
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.callout).fontWeight(on ? .medium : .regular).lineLimit(3).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    if let detail { Text(detail).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: backdrop)).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading) }
                }
                Spacer(minLength: 0)
                if let key { Text(key).font(.system(size: 11)).foregroundStyle(theme.inboxInk(.secondaryText, over: backdrop)).accessibilityHidden(true) }
            }
        }
        .buttonStyle(InboxReviewRowStyle(on: on, focused: outline.map { $0 == id } ?? (focused && cursor == id)))
        .accessibilityLabel(label).accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("inbox-review-row")
    }
}

/// Takes the keyboard for the list behind its rows: ⌘1 or Tab, then the arrows, Return and Space;
/// 1–9 choose the current request's answer of that number (#400).
struct InboxListKeys: NSViewRepresentable {
    let request: Int
    let focused: (Bool) -> Void
    let move: (Int) -> Void
    let open: () -> Void
    var digit: (Int) -> Bool = { _ in false }
    final class Keys: NSView {
        var request = 0
        var focused: (Bool) -> Void = { _ in }, move: (Int) -> Void = { _ in }, open: () -> Void = {}
        var digit: (Int) -> Bool = { _ in false }
        override var acceptsFirstResponder: Bool { true }
        override var canBecomeKeyView: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
        override func becomeFirstResponder() -> Bool { focused(true); return true }
        override func resignFirstResponder() -> Bool { focused(false); return true }
        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { super.keyDown(with: event); return }
            switch event.keyCode {
            case 125: move(1)
            case 126: move(-1)
            case 36, 49, 76: open()
            default:
                if let number = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(number), digit(number) { return }
                super.keyDown(with: event)
            }
        }
    }
    func makeNSView(context: Context) -> Keys { let view = Keys(); view.request = request; update(view); return view }
    func updateNSView(_ view: Keys, context: Context) {
        update(view)
        guard view.request != request else { return }
        view.request = request
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
    private func update(_ view: Keys) { view.focused = focused; view.move = move; view.open = open; view.digit = digit }
}

/// A row of the list: the one on the page is filled, the one with the keyboard outlined.
struct InboxReviewRowStyle: ButtonStyle {
    let on: Bool, focused: Bool
    @State private var hovering = false
    @Environment(\.workspaceTheme) private var theme
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: InboxButtonStyle.radius)
        configuration.label
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(theme.textColor.opacity(on ? 0.13 : hovering || configuration.isPressed ? 0.07 : 0)))
            .overlay(shape.strokeBorder(focused ? theme.focusColor : .clear, lineWidth: 2))
            .contentShape(shape)
            .onHover { hovering = $0 }
    }
}

/// In the bar: how far the request is, and its reviews to open.
struct InboxReviewMenu: View {
    @ObservedObject var inbox: InboxController
    let item: InboxItem
    let openReview: (InboxItem, String) -> Void
    let showDiscussion: (InboxItem) -> Void
    var body: some View {
        let approval = inbox.session?.approval(item), viewed = inbox.session?.viewedReview(item)
        Menu {
            Button("Discussion") { showDiscussion(item) }
            Divider()
            ForEach(inbox.host(item)?.view.inboxReviewRows(item) ?? []) { review in
                let approved = inbox.session?.isApproved(item, review.id) ?? false
                Toggle(isOn: Binding(get: { viewed == review.id }, set: { _ in openReview(item, review.id) })) {
                    Text((approved ? "✓ " : "") + review.name + " (" + review.detail(approved: approved) + ")")
                }
            }
        } label: {
            InboxButtonLabel(title: approval.map { "\($0.approved) of \($0.total) approved" } ?? "Reviews", symbol: "doc.text.magnifyingglass", trailingSymbol: "chevron.down")
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(InboxButtonStyle(compact: true))
        .help("The reviews of this request").accessibilityIdentifier("inbox-review-menu")
    }
}

extension WorkspaceTheme {
    func inboxInk(_ role: Role, over background: String?) -> Color {
        guard let background else { return color(role) }
        return Color(nsColor: NSColor(themeHex: inboxReadableInk(color(role), over: background)))
    }
}
