import SwiftUI
import YmuxCore
import YmuxMac
import YmuxCanvas
import YmuxProtocol

/// A goal page's tabs. Reviews aren't one since #309: each is a sidebar item under its goal.
/// A goal page's tabs. Reviews (#323) is there only while the goal has reviews.
enum GoalTab: String, CaseIterable { case discussion = "Discussion", canvas = "Canvas", artifacts = "Artifacts", reviews = "Reviews" }

/// A compact segmented picker for page tabs in the workspace toolbar.
struct WorkspaceTabPicker<Selection: Hashable, Content: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: Selection
    @ViewBuilder let content: () -> Content

    var body: some View {
        Picker(title, selection: $selection, content: content).pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}

/// The goal page's tabs in the toolbar. It observes the goal's own host, as the page does, so a
/// remote goal's counts follow its host's changes (#324); the window doesn't observe that host.
struct GoalTabPicker: View {
    @LiveModel var host: any WorkspaceHost
    let goalID: String
    let showsCounts: Bool
    @Binding var tab: GoalTab
    var body: some View {
        let goalID = goalID
        // Its labels, as one query: the picker redraws when they change, not with every post.
        let labels = host.view.derived("goalTabLabels", goalID) { view -> [String] in
            let goal = view.goal(goalID)
            // Counts current artifacts only (#316): finished ones are out of the way.
            // Each review is an item under the goal in the sidebar (#309); the Reviews tab lists them
            // all, hidden ones too, and only a goal with reviews has it (#323). Its label counts the
            // ones not done (#324), as Artifacts counts current entries.
            return [GoalArtifact.tabTitle(goal?.artifacts), goal?.reviewGuides?.isEmpty == false ? ReviewGuide.tabTitle(goal?.reviewGuides) : ""]
        }
        let artifactsTitle = labels[0]
        let hasReviews = !labels[1].isEmpty
        let reviewsTitle = labels[1]
        let shortcuts = [("Discussion", ShortcutAction.focusDiscussion), ("Canvas", .focusCanvas), ("Artifacts", .focusArtifacts), ("the goal's first review", .showReview)]
            .compactMap { name, action in Shortcuts.keys(action).map { name + " " + $0 } }.joined(separator: " · ")
        let counts = (hasReviews ? [artifactsTitle, reviewsTitle] : [artifactsTitle]).joined(separator: " · ")
        WorkspaceTabPicker(title: "Goal tabs", selection: $tab) {
            ForEach(GoalTab.allCases.filter { $0 != .reviews || hasReviews }, id: \.self) { tab in
                Text(showsCounts && tab == .artifacts ? artifactsTitle : showsCounts && tab == .reviews ? reviewsTitle : tab.rawValue).tag(tab)
            }
        }
        .help(showsCounts ? shortcuts : counts + (shortcuts.isEmpty ? "" : "\n" + shortcuts))
    }
}

/// A window's one-shot request to reveal a message once its discussion is present.
struct GoalDiscussionReveal: Equatable {
    let goalID: String
    let target: LedgerScrollTarget
    var fromLink = false
}

struct NextGoalPage: View {
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    /// The agents a due check waits for, while the goal waits on outside work.
    private func checkBlockers(_ goal: Goal) -> [String] {
        let view = workspaceView
        guard goal.status == "active", view.goalWorkState(goal) == .external else { return [] }
        return view.dueCheckBlockers(goal).map { view.agentName($0) }
    }
    @ObservedObject var terminals: TerminalPool
    let goalID: String
    @Binding var tab: GoalTab
    @Binding var discussionReveal: GoalDiscussionReveal?
    let pendingDoneAction: String?
    /// What the page holds for the goal it shows. The page stays when you switch goals
    /// (#268): rebuilding it, its web view and its controls was most of a switch's time.
    /// So this state is kept per goal (`GoalScoped`), and every goal, including one you
    /// come back to, starts from these values as a new page did. The parts that keep
    /// state of their own (the reply box with its drafts and undo, the Needs-you panel,
    /// the other tabs) are still made anew for each goal with `.id(goalID)`.
    private struct PerGoal {
        var expandedCount = 0
        var discussionChoiceReplies: Set<String> = []
        var scrollTarget: LedgerScrollTarget?
        var replyRequest = 0
        var editingComment: GoalLedgerEntry?
        var deletingComment: GoalLedgerEntry?
        var error: String?
        /// The message to keep rendered in a long discussion; it stays after the search closes.
        var discussionFocus: String?
    }
    @State private var perGoal = GoalScoped(PerGoal())
    private var page: PerGoal { get { perGoal.value(for: goalID) } nonmutating set { perGoal.set(newValue, for: goalID) } }
    private var expandedCount: Int { get { page.expandedCount } nonmutating set { page.expandedCount = newValue } }
    private var scrollTarget: LedgerScrollTarget? { get { page.scrollTarget } nonmutating set { page.scrollTarget = newValue } }
    private var replyRequest: Int { get { page.replyRequest } nonmutating set { page.replyRequest = newValue } }
    private var editingComment: GoalLedgerEntry? { get { page.editingComment } nonmutating set { page.editingComment = newValue } }
    private var deletingComment: GoalLedgerEntry? { get { page.deletingComment } nonmutating set { page.deletingComment = newValue } }
    private var error: String? { get { page.error } nonmutating set { page.error = newValue } }
    private var discussionFocus: String? { get { page.discussionFocus } nonmutating set { page.discussionFocus = newValue } }
    @State private var pageHeight: CGFloat = 800
    private var goal: Goal? { workspaceView.goal(goalID) }
    var body: some View {
        let _ = PerfMarks.mark("page.body")
        if let goal {
            let entries = workspaceView.goalLedger(goalID)
            // Use the same bounded window as Find for links deep in a long discussion (#527).
            let request = discussionReveal.flatMap { $0.goalID == goalID ? $0 : nil }
            let requested = request?.target
            let focus = request?.fromLink == true && entries.contains(where: { $0.id == requested?.entryID && $0.deletedAt == nil })
                ? requested?.entryID : discussionFocus
            let baseDiscussion = GoalDiscussion(entries: entries, openActions: goal.humanActions, expandedCount: expandedCount,
                                                focus: focus, retainingHistoryForReplies: page.discussionChoiceReplies)
            let expansion = requested.flatMap { baseDiscussion.expandedCount(revealing: $0.entryID, current: expandedCount) }
            let target = expansion != nil ? requested : scrollTarget
            let highlight = target?.action.map {
                goal.status != "done" && $0 != pendingDoneAction && goal.humanActions.contains($0)
            } ?? true
            let discussion = if let expansion, expansion != expandedCount {
                GoalDiscussion(entries: entries, openActions: goal.humanActions, expandedCount: expansion,
                               focus: discussionFocus, retainingHistoryForReplies: page.discussionChoiceReplies)
            } else { baseDiscussion }
            VStack(spacing: 0) {
                NeedsYouPanel(model: model, goal: goal, discussion: discussion, reveal: { reveal(.init(entryID: $0, action: $1), in: discussion) }, reply: reply,
                              pageHeight: pageHeight).id(goalID)
                if goal.status != "done", !goal.checks.isEmpty { ScheduledChecksPanel(goal: goal, discuss: discuss, pollNow: { model.pollPullRequestWatchNow(goalID: goalID, checkID: $0.id) }, polling: model.view.pullRequestPollsRunning,
                                                                                         triggerApproval: { check in (model as? Coordinator).flatMap { c in check.scriptTrigger.map { c.resolve($0).word } } }, blockers: checkBlockers(goal), maxRowsHeight: max(100, pageHeight * 0.25)).id(goalID) }
                notices(goal)
                if let mover = RemoteHosts.shared.mover, goal.move != nil { GoalMoveBanner(goal: goal, model: model, mover: mover) }
                // A remote goal's requests to this Mac, and a local goal's link back to the one it serves (#313).
                // A trusted goal (#362) shows its mark there too; the panel draws nothing otherwise.
                if let remote = model as? RemoteHost, let runner = RemoteHosts.shared.localTasks {
                    LocalTaskPanel(goal: goal, host: remote, runner: runner, pageHeight: pageHeight)
                }
                if let origin = goal.localTaskFor, !(model is RemoteHost) { LocalTaskOriginBanner(origin: origin) }
                switch tab {
                case .discussion:
                    DiscussionFindPane(identity: goalID, entries: entries, focus: Binding(get: { discussionFocus }, set: { discussionFocus = $0 })) { find, moveFind in
                        let _ = PerfMarks.mark("thread.begin")
                        let thread = NextThreadHTML.thread(model, goal: goal, entries: entries, discussion: discussion)
                        let _ = PerfMarks.mark("thread.end")
                        let apps = InlineAppPage.goal(model, goalID: goalID, entries: discussion.visibleEntries)
                        let assets: URL? = model.goalLedgerURL(goalID)?.deletingLastPathComponent()
                        LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks), assetDirectory: assets, identity: goalID, entryCount: discussion.entryCount, opensAtBottom: true, revealNewEntry: discussion.lastAuthorID == "human", opensTallIncomingAtStart: true, scrollTarget: target, highlightScrollTarget: highlight,
                                      find: find, onFindEdge: moveFind, fetchAsset: (model as? RemoteHost).map { host in { path in await host.fetchAttachment(goalID: goalID, path: path) } }, onAttachmentError: { model.ui.errorMessage = $0 },
                                      onLink: { LocalLinks.openGoalLink($0, model: model, goalID: goalID) }, handle: workspace?.commands.discussion,
                                      mentionHost: model, apps: apps, onChoice: answerChoice, onAction: handle)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .keyboardRegion(.discussion)
                    }
                case .canvas:
                    NextCanvas(model: model, scope: .goal(goalID)).id(goalID)
                case .artifacts:
                    NextArtifactsPage(model: model, goal: goal).id(goalID)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .keyboardRegion(.artifacts, prefersContent: false)
                case .reviews:
                    NextReviewsPage(model: model, goal: goal).id(goalID)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                if let mark = goal.move, mark.stage == .moved {
                    GoalMovedFooter(mark: mark)
                } else if goal.status == "done" {
                    HStack {
                        Label("Completed " + (goal.completedAt ?? goal.updatedAt).formatted(date: .abbreviated, time: .shortened), systemImage: "checkmark.circle").foregroundStyle(.secondary)
                        Spacer()
                        Button("Reopen") { run { try model.setGoalStatus(goalID, status: "active") } }
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                } else {
                    // A remote goal's replies until its host confirms them (step 6b).
                    if let remote = model as? RemoteHost { PendingCommandsList(host: remote, goalID: goalID).id(goalID).padding(.horizontal, 16).padding(.top, 8) }
                    NextComposer(model: model, goalID: goalID, replyRequest: replyRequest, fontSize: workspaceView.state.settings.discussionTextSize).equatable().id(goalID)
                }
            }
            // The whole page counts as Discussion for focus (the Needs-you panel, find bar).
            .keyboardRegion(.discussion, outline: false)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
            // ⇧⌘J: the composer takes this goal's reply target and focus, like Reply.
            .onReceive(NotificationCenter.default.publisher(for: .composerReply)) { note in
                guard note.object as? String == goalID, workspace.receivesRequests else { return }
                tab = .discussion; replyRequest += 1
            }
            .task(id: request) {
                guard let request else { return }
                let id = request.target.entryID
                if expansion == nil, let remote = model as? RemoteHost {
                    await remote.loadEntry(id, in: goalID)
                }
                guard !Task.isCancelled, discussionReveal == request else { return }
                if request.fromLink {
                    if workspaceView.goalLedger(goalID).contains(where: { $0.id == id && $0.deletedAt == nil }) {
                        discussionFocus = id
                        scrollTarget = request.target
                    }
                } else { reveal(request.target, in: baseDiscussion) }
                discussionReveal = nil
            }
            // On showing a goal, and on switching to another (the page stays, #268).
            .onChange(of: goalID, initial: true) { _, _ in
                // A remote goal's page shows its whole discussion: fetch it and keep it current.
                (model as? RemoteHost)?.watch(goalID)
                PerfMarks.mark("ensureLedger.begin")
                run { try model.ensureGoalLedger(goalID) }
                PerfMarks.mark("ensureLedger.end")
            }
            .sheet(item: Binding(get: { editingComment }, set: { editingComment = $0 })) { GoalCommentEditor(model: model, goalID: goalID, entry: $0) }
            .alert("Delete this message?", isPresented: Binding(get: { deletingComment != nil }, set: { if !$0 { deletingComment = nil } }), presenting: deletingComment) { entry in
                Button("Cancel", role: .cancel) { deletingComment = nil }
                Button("Delete", role: .destructive) {
                    run { try model.deleteGoalLedgerComment(goalID, entryID: entry.id, expectedRevision: entry.revision ?? 0) }
                    deletingComment = nil
                }
            } message: { _ in Text("It's removed from the discussion. Work already in progress isn't affected.") }
        } else {
            ContentUnavailableView("Goal unavailable", systemImage: "questionmark.folder")
        }
    }
    @ViewBuilder private func notices(_ goal: Goal) -> some View {
        let lines = [error, workspaceView.goalPauseReason(goal), workspaceView.goalProjectIDs(goal).isEmpty ? "No project yet. The lead agent will choose one before starting." : nil,
                     model.view.ledgerExportErrors[goalID].map { _ in "Saved in ymux, but the copy in your vault is out of date." }].compactMap { $0 }
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { Text($0) }
                if model.view.ledgerExportErrors[goalID] != nil { Button("Retry vault copy") { model.exportGoalLedgers() }.buttonStyle(.link) }
            }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
        }
    }
    private func reply(_ source: GoalActionSource) {
        var draft = model.goalLedgerDraft(source.goal.id); draft.action = source.action
        run { try model.saveGoalLedgerDraft(source.goal.id, draft: draft) }
        if source.goal.id == goalID { tab = .discussion; replyRequest += 1 } else { model.ui.openGoalDiscussion(source.goal.id) }
    }
    /// Checks belong to the lead, so a change goes through the discussion. An
    /// unfinished reply is kept as it is.
    private func discuss(_ check: GoalCheck) {
        var draft = model.goalLedgerDraft(goalID)
        if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.text = "About the scheduled check \u{201C}\(check.condition)\u{201D}: "
            run { try model.saveGoalLedgerDraft(goalID, draft: draft) }
        }
        tab = .discussion; replyRequest += 1
    }
    private func reveal(_ target: LedgerScrollTarget, in discussion: GoalDiscussion) {
        tab = .discussion
        guard let expansion = discussion.expandedCount(revealing: target.entryID, current: expandedCount) else { return }
        expandedCount = expansion
        scrollTarget = target
    }
    private func answerChoice(entryID: String, index: Int, selected: [String]) {
        guard let goal = workspaceView.goal(goalID),
              let reply = DiscussionActionChoices.reply(goal: goal, entries: workspaceView.goalLedger(goalID),
                                                       entryID: entryID, actionIndex: index, selected: selected) else { return }
        let requestID = UUID().uuidString
        run {
            try model.answerHumanAction(goalID, action: reply.action, text: reply.text, requestID: requestID)
            page.discussionChoiceReplies.insert(requestID)
        }
    }

    private func handle(_ operation: String, _ id: String, _ value: String) {
        guard id == goalID else { return }
        switch operation {
        case "expand": expandedCount += 20
        case "edit", "delete":
            guard let entry = workspaceView.goalLedger(goalID).first(where: { $0.id == value }), operation == "edit" ? entry.canModify : entry.canDelete else { error = "That message is no longer available."; return }
            if operation == "edit" { editingComment = entry } else { deletingComment = entry }
        default: break
        }
    }
    private func run(_ operation: () throws -> Void) { do { try operation(); error = nil } catch { self.error = error.localizedDescription } }
}

/// What agents need: recorded actions (including
/// subgoals'), live input requests, and anything that needs a nudge.
struct NeedsYouPanel: View {
    @Environment(\.workspaceTheme) private var theme
    /// Inbox mode's card shows this item already (#376).
    @Environment(\.inboxHidden) private var inboxHidden
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goal: Goal
    let discussion: GoalDiscussion
    let reveal: (String, String) -> Void
    let reply: (GoalActionSource) -> Void
    /// The goal page's height, which decides how much of it the panel takes (#490).
    var pageHeight: CGFloat = .infinity
    @State private var rowsHeight: CGFloat = 0
    @State private var width: CGFloat = .infinity
    @State private var showAll = false
    /// Requests opened in place, and those cut off now (#490).
    @State private var expanded: Set<GoalActionSource.ID> = []
    @State private var cut: Set<GoalActionSource.ID> = []
    @State private var error: String?
    /// The action being rewritten in place (#159), and its draft text.
    @State private var editing: GoalActionSource.ID?
    @State private var editText = ""
    @FocusState private var editFocused: Bool
    /// What the panel lists. One query, so the panel redraws when this changes, not with every goal or agent.
    private struct Requests: Equatable {
        var actions: [GoalActionSource] = []
        var inputs: [Session] = []
        var rootID: String
        var problems: [BackgroundProblem] = []
        var note: String?
        var noteKind: String?
        /// The requests about an agent's denied call (#477), by the request's ID.
        var denied: [GoalActionSource.ID: DeniedCallRequest] = [:]
    }
    private static func requests(_ view: WorkspaceView, _ id: String) -> Requests {
        guard let goal = view.goal(id) else { return Requests(rootID: id) }
        // Why a background goal (or its top-level goal) left Background (#295).
        let rootID = view.goalRootID(id), done = goal.status == "done"
        let actions = done ? [] : view.goalActionSources(goal)
        return Requests(actions: actions, inputs: done ? [] : view.goalInputSessions(goal), rootID: rootID,
                        problems: done ? [] : view.goal(rootID)?.backgroundProblems ?? [],
                        note: goal.status == "active" ? view.attentionNote(goal) : nil, noteKind: view.attentionNoteProblemKind(goal),
                        denied: actions.reduce(into: [:]) { $0[$1.id] = view.deniedCallRequest($1.goal, $1.action) })
    }
    var body: some View {
        let id = goal.id
        let requests = workspaceView.derived("needsYouPanel", id) { Self.requests($0, id) }
        let actions = requests.actions.filter { source in !(inboxHidden?.coversAction(goalID: source.goal.id, action: source.action) ?? false) }
        let inputs = requests.inputs.filter { session in
            !(inboxHidden?.coversSession(session.id, requests: workspaceView.attention.filter { $0.sessionID == session.id }.map(\.id)) ?? false)
        }
        let rootID = requests.rootID
        let allProblems = requests.problems
        let problems = allProblems.filter { !(inboxHidden?.coversProblem($0.key) ?? false) }
        // Inbox mode's card shows the problem the note is about, so the note isn't repeated here either.
        let hiddenKind = allProblems.first { inboxHidden?.coversProblem($0.key) ?? false }?.kind
        let note: String? = hiddenKind != nil && hiddenKind == requests.noteKind ? nil : requests.note
        // A problem that says what the note says takes the note's place, with its buttons (#295).
        let noteKind = note == nil ? nil : requests.noteKind
        let noteCovered = noteKind.map { kind in problems.contains { $0.kind == kind } } ?? false
        // The lead's connection warning already has its reason and recovery actions below.
        let leadWarning = note != nil && note == workspaceView.claudeStartProblems[goal.managerID] &&
            inputs.contains { $0.id == goal.managerID && $0.provider == .agy }
        let hasRequests = !actions.isEmpty || !inputs.isEmpty || !problems.isEmpty
        if hasRequests || note != nil {
            let tint = theme.attentionPanelOpacity()
            let layout = NeedsYouLayout(pageHeight: pageHeight, rows: inputs.count + NeedsYouLayout.listed(actions.count, showAll: showAll), width: width)
            VStack(alignment: .leading, spacing: layout.compact ? 6 : 8) {
                if !problems.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: GoalSections.backgroundSymbol).font(.caption).foregroundStyle(theme.attentionColor)
                        Text("Out of Background").font(.caption.weight(.semibold)).foregroundStyle(theme.attentionColor).textCase(.uppercase)
                    }
                    .accessibilityElement(children: .combine)
                    ForEach(problems, id: \.key) { problem in
                        withButtons(HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(theme.attentionColor)
                            Text(GoalMentionHosts.shared.titles(in: problem.reason, on: model)).textSelection(.enabled)
                        }) {
                            if noteCovered, problem.kind == noteKind { noteButtons.font(.callout) }
                            if problem.canDismiss, model.canDismissBackgroundProblems {
                                Button("Dismiss") { run { try model.dismissBackgroundProblem(rootID, key: problem.key) } }
                                    .dimLightButton(theme).font(.callout)
                            }
                        }
                        .help("Since " + problem.since.formatted(date: .abbreviated, time: .shortened) + ". The goal goes back to Background once this is resolved.")
                        .accessibilityIdentifier("backgroundProblem")
                    }
                }
                if !actions.isEmpty || !inputs.isEmpty {
                    HStack(spacing: 6) {
                        Text("Needs you").font(.caption.weight(.semibold)).foregroundStyle(theme.attentionColor).textCase(.uppercase)
                        queuePlace.font(.caption).foregroundStyle(theme.secondaryTextColor)
                        // In the header, so it doesn't take a line of its own (#490).
                        if let more = NeedsYouLayout.moreButton(actions.count, showAll: showAll) {
                            Spacer(minLength: 8)
                            Button(more) { showAll.toggle() }.buttonStyle(.link).font(.caption).accessibilityIdentifier("needs-you-more")
                        }
                    }
                }
                // Many questions or expanded actions scroll inside the panel instead of
                // pushing the discussion off the page (#109).
                let inputIDs = Set(inputs.filter { !leadWarning || $0.id != goal.managerID }.map(\.id))
                let asked = workspaceView.attention.filter { inputIDs.contains($0.sessionID) }
                let cards = asked.compactMap { request in request.card.map { (request: request, card: $0) } }
                // What an agent asks that has no card gets a row that leads to its terminal.
                let rowIDs = Set(asked.filter { $0.card == nil }.map(\.sessionID))
                let panelMaxHeight = cards.isEmpty ? layout.maxRowsHeight : max(layout.maxRowsHeight, min(360, pageHeight * 0.44))
                let rows = VStack(alignment: .leading, spacing: layout.rowSpacing) {
                    ForEach(cards, id: \.request.id) { item in ApprovalCardView(model: model, request: item.request, card: item.card) }
                    ForEach(inputs.filter { inputIDs.contains($0.id) && rowIDs.contains($0.id) }) { session in
                        let agy = session.provider == .agy
                        let action = agy ? (workspaceView.claudeStartProblems[session.id] == nil ? " needs tool approval" : " disconnected from ymux") : " is asking a question"
                        row(icon: "bubble.left.and.exclamationmark.bubble.right", text: workspaceView.agentName(session) + action, context: nil, layout: layout) {
                            Button(agy ? "View agent" : "Answer") { model.ui.openConversation(session.id) }.attentionProminent(theme)
                        }
                    }
                    let visible = Array(actions.prefix(NeedsYouLayout.listed(actions.count, showAll: showAll)))
                    ForEach(visible) { source in
                        if editing == source.id { editRow(source) } else {
                        let denied = requests.denied[source.id]
                        let sourceID = source.goal.id == goal.id ? discussion.openActions.first { $0.action == source.action }?.sourceID : nil
                        row(icon: "circle", text: source.action, actionGoalID: source.goal.id, context: source.goal.id == goal.id ? nil : "From subgoal · " + source.goal.title,
                            layout: layout, expandID: source.id, open: {
                            if let sourceID { reveal(sourceID, source.action) } else if source.goal.id != goal.id { model.ui.openGoalDiscussion(source.goal.id) }
                        }) {
                            Button { editText = source.action; editing = source.id; editFocused = true } label: { Image(systemName: "pencil") }
                                .dimLightButton(theme).help("Edit this action without telling the agent").accessibilityLabel("Edit action")
                            Button("Reply") { reply(source) }.dimLightButton(theme)
                            // Done doesn't allow anything, so it isn't beside the buttons that do.
                            if denied?.text == nil { Button("Done") { run { try model.completeHumanAction(source.goal.id, action: source.action) } }.attentionProminent(theme) }
                        }
                        if let denied {
                            DeniedCallView(model: model, goalID: source.goal.id, request: denied, decline: { text in
                                run { try model.answerHumanAction(source.goal.id, action: source.action, text: text, requestID: UUID().uuidString) }
                            })
                            .padding(.leading, 19)
                        }
                        if let choices = source.goal.choices(for: source.action) {
                            ActionChoicesView(choices: choices, answer: { text in
                                run { try model.answerHumanAction(source.goal.id, action: source.action, text: text, requestID: UUID().uuidString) }
                            })
                            .padding(.leading, 19)
                        }
                        }
                    }
                }
                ScrollView {
                    rows.padding(.trailing, rowsHeight > panelMaxHeight ? 12 : 0)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(rowsHeight, panelMaxHeight))
                if let note, !noteCovered {
                    withButtons(HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(leadWarning ? theme.attentionColor : theme.secondaryTextColor)
                        Text(note).foregroundStyle(leadWarning ? theme.textColor : theme.secondaryTextColor)
                    }) { noteButtons }.font(.callout)
                }
                if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .padding(.horizontal, 12).padding(.vertical, layout.verticalPadding)
            .background(RoundedRectangle(cornerRadius: 10).fill(theme.attentionColor.opacity(hasRequests ? tint.fill : 0)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(hasRequests ? theme.attentionColor.opacity(tint.border) : theme.borderColor))
            .padding(.horizontal, 16).padding(.top, layout.compact ? 8 : 12).padding(.bottom, 4)
        }
    }
    /// A note and its buttons on one line while the note keeps room to be read; with more buttons
    /// than that leaves room for, they go under it.
    private func withButtons<Note: View, Buttons: View>(_ note: Note, @ViewBuilder buttons: () -> Buttons) -> some View {
        let buttons = buttons()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                note.frame(minWidth: 0, idealWidth: 420, maxWidth: .infinity, alignment: .leading)
                buttons
            }
            VStack(alignment: .leading, spacing: 6) {
                note.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) { buttons }.padding(.leading, 19)
            }
        }
    }
    /// What the attention note offers: for a lead whose terminal needs the user, or that isn't
    /// connected, its terminal and Restart lead (#405, #406); otherwise asking for an update.
    @ViewBuilder private var noteButtons: some View {
        if model.view.lostConversationIDs.contains(goal.managerID), let owner = model.view.goalOwner(goal) {
            if !(model is RemoteHost) {
                Button("Start New Lead") { AgentActions.startNewLead(model, owner) }
                    .help("Replaces this lead. The goal's discussion, workers and updates stay.")
            }
        } else if model.view.leadNeedsTerminal(goal) {
            Button("Open terminal") { model.ui.openConversation(goal.managerID) }
            if !(model is RemoteHost) {
                Button("Restart lead") { let id = goal.id; model.ui.perform { try await model.restartGoalLead(id) } }
                    .disabled(model.view.goalOwner(goal).map { model.view.restartingAgents.contains($0.id) } ?? true)
                    .help("Ends the lead agent's process and starts it again on the same conversation. Anything open in its terminal, such as a dialog or text you haven't sent, closes. ymux then sends the messages waiting for it.")
            }
        } else {
            Button("Ask for an update") { run { try model.requestGoalReview(goal.id) } }
                .disabled(goal.reviewState == "sending")
        }
    }
    /// A request's row. A chevron expands truncated requests in place (#490). On compact pages
    /// the request text itself does the same (#494).
    private func row<Buttons: View>(icon: String, text: String, actionGoalID: String? = nil, context: String?, layout: NeedsYouLayout, expandID: GoalActionSource.ID? = nil,
                                    open: (() -> Void)? = nil, @ViewBuilder buttons: () -> Buttons) -> some View {
        let opened = expandID.map { expanded.contains($0) } ?? false
        let request = layout.request(cut: expandID.map { cut.contains($0) } ?? false, expanded: opened)
        func toggle() {
            guard let expandID else { return }
            if opened { expanded.remove(expandID) } else { expanded.insert(expandID) }
        }
        let toggleHelp = opened ? "Show less of this request" : "Show all of this request"
        let activate = request.textToggles ? toggle : open
        let help: String
        if request.textToggles { help = toggleHelp }
        else if open != nil { help = "Show where this was asked" }
        else { help = actionGoalID != nil ? GoalMentionHosts.shared.plain(text, on: model) : text }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(theme.attentionColor)
            VStack(alignment: .leading, spacing: 2) {
                if let context { Text(context).font(.caption).foregroundStyle(.secondary) }
                // Actions are Markdown; their safe links open on click (#187).
                let words = Group {
                    if actionGoalID != nil { GoalMentionText(text, model: model) } else { Text(verbatim: text) }
                }
                // A selectable one-line Text keeps its single-line field editor when the row
                // grows. Let taps reach the disclosure gesture and keep Copy in the menu.
                CutOffText(words: Group {
                    if request.textToggles {
                        words.textSelection(.disabled).contextMenu {
                            Button("Copy request") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(text, forType: .string)
                            }
                            if let open { Button("Show where this was asked", action: open) }
                        }
                    } else { words.textSelection(.enabled) }
                }, lineLimit: request.lineLimit) { isCut in
                    guard let expandID else { return }
                    if isCut { cut.insert(expandID) } else { cut.remove(expandID) }
                }
                    .tint(theme.linkColor) // Links in the text; the app's tint is the accent.
                    .environment(\.openURL, OpenURLAction { url in
                        if ReviewLinks.open(url) { return .handled }
                        if let safe = LedgerMarkdown.linkURL(url.absoluteString), let actionGoalID {
                            LocalLinks.openGoalLink(safe, model: model, goalID: actionGoalID)
                        }
                        return .handled
                    })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { activate?() }
            .help(help)
            // Expose the row's action to VoiceOver.
            .accessibilityAddTraits(activate == nil ? [] : .isButton)
            .accessibilityAction { activate?() }
            if request.showsChevron {
                Button(action: toggle) {
                    Image(systemName: opened ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.borderless).foregroundStyle(theme.secondaryTextColor)
                .help(toggleHelp)
                .accessibilityLabel(opened ? "Show less" : "Show all").accessibilityIdentifier("needs-you-expand")
            }
            HStack(spacing: 6) { buttons() }.controlSize(.small)
        }
    }
    /// Rewrites the action in place. The agent isn't told now; it sees the change
    /// in the discussion and the goal the next time it works on it.
    private func editRow(_ source: GoalActionSource) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "pencil").font(.system(size: 11)).foregroundStyle(theme.attentionColor)
            TextField("Action", text: $editText, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
                .focused($editFocused).onSubmit(save).onExitCommand { editing = nil }
                .accessibilityLabel("Edit action")
            HStack(spacing: 6) {
                Button("Cancel") { editing = nil }.dimLightButton(theme)
                Button("Save", action: save).attentionProminent(theme)
                    .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.controlSize(.small)
        }
        .help("Saved for you only; the agent isn't messaged")
    }
    private func save() {
        guard let id = editing, let source = workspaceView.goalActionSources(goal).first(where: { $0.id == id }) else { editing = nil; return }
        run { try model.editHumanAction(source.goal.id, action: source.action, to: editText); editing = nil }
    }
    private func run(_ operation: () throws -> Void) { do { try operation(); error = nil } catch { self.error = error.localizedDescription } }
    /// How long the goal has waited and where it is among the goals that need you,
    /// so after ⇧⌘J you know where you are in the list: "waiting 3h · 4 of 20".
    @ViewBuilder private var queuePlace: some View {
        // Every host's goals share the sidebar's sections, so the place counts them all (#274).
        let rows = RemoteHosts.shared.needsYouRows(fallback: model.projection)
        let place = rows.firstIndex(of: goal.id).map { "\($0 + 1) of \(rows.count)" }
        if let since = model.projection.goals[goal.id]?.waitingSince {
            TimelineView(.everyMinute) { context in
                Text((["waiting " + Coordinator.shortWait(context.date.timeIntervalSince(since))] + [place].compactMap { $0 }).joined(separator: " · "))
            }
        } else if let place {
            Text(place)
        }
    }
}

/// The lead's scheduled checks (#185): what ymux will remind it to look at, how,
/// and when. Collapsed to the next one; read-only, since the lead owns them.
struct ScheduledChecksPanel: View {
    @Environment(\.workspaceTheme) private var theme
    let goal: Goal
    let discuss: (GoalCheck) -> Void
    /// A watched pull request's "Poll now" (#257), and the pull requests being polled now.
    var pollNow: (GoalCheck) -> Void = { _ in }
    var polling: Set<String> = []
    /// A script trigger's approval state for a check that waits on one (`TriggerWaitResolution.word`).
    var triggerApproval: (GoalCheck) -> String? = { _ in nil }
    /// The sessions a due check is holding for, by name (#239).
    var blockers: [String] = []
    var maxRowsHeight: CGFloat = .infinity
    @State private var expanded = false
    @State private var rowsHeight: CGFloat = 0
    var body: some View {
        // Each minute, so a watch that stops polling shows as stale by itself (#444).
        TimelineView(.everyMinute) { context in panel(now: context.date) }
    }
    /// When ymux last polled a check's watch, if that was more than 3 × its interval ago and it
    /// should poll: the goal is active and, for a script trigger, a version approved for it runs.
    private func staleSince(_ check: GoalCheck, now: Date) -> Date? {
        guard goal.status == "active", check.polledWatch != nil, check.scriptTrigger == nil || triggerApproval(check) == "approved" else { return nil }
        return check.watchStaleSince(now: now)
    }
    @ViewBuilder private func panel(now: Date) -> some View {
        let checks = goal.checks.sorted { $0.nextCheck < $1.nextCheck }
        let stale = checks.compactMap { staleSince($0, now: now) }
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(expanded ? 90 : 0))
                    Image(systemName: "clock")
                    Text(checks.count == 1 ? "1 scheduled check" : "\(checks.count) scheduled checks").fontWeight(.medium)
                    if !expanded, let next = checks.first { Text("· " + summary(next)).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer()
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).font(.callout)
            .help(expanded ? "Hide scheduled checks" : "Show what the lead agent will be reminded to check")
            .accessibilityLabel(expanded ? "Hide scheduled checks" : "Show scheduled checks")
            if !expanded, let oldestWake = checks.compactMap({ goal.pendingWatchWakeAt(for: $0) }).min() {
                Label(watchWakeStatus(oldestWake), systemImage: "clock").font(.caption).foregroundStyle(.orange)
            }
            if let oldest = stale.min() {
                Label((stale.count == 1 ? "ymux hasn't polled a watch" : "ymux hasn't polled \(stale.count) watches") + " since " + time(oldest) + ", so a change may not have woken the lead agent. Poll now, or check it yourself.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .help("ymux polls each watch at its interval. This one has gone more than three intervals without a poll; the lead agent sees the same note when it reads the goal.")
            }
            if expanded {
                // Up to 20 checks scroll inside the panel instead of pushing the discussion off the page.
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(checks) { check in
                            let pendingWake = goal.pendingWatchWakeAt(for: check)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: "circle.dotted").font(.system(size: 11)).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(check.condition).textSelection(.enabled)
                                    Text("How: " + check.method).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    if let watch = check.polledWatch {
                                        PullRequestWatchRow(watch: watch, polling: polling.contains(watch.key), staleSince: staleSince(check, now: now), pendingWake: pendingWake)
                                    }
                                    else if let wait = check.scriptTrigger { TriggerWaitingRow(wait: wait, approval: triggerApproval(check)) }
                                    Text(detail(check)).font(.caption).foregroundStyle(.secondary)
                                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                                VStack(alignment: .trailing, spacing: 4) {
                                    Button("Ask to change") { discuss(check) }.controlSize(.small)
                                        .help("Start a reply to the lead agent about this check")
                                    if let watch = check.polledWatch {
                                        Button("Poll now") { pollNow(check) }.controlSize(.small)
                                            .disabled(goal.status != "active" || (polling.contains(watch.key) && pendingWake == nil))
                                            .help("Poll for changes now and retry delivery of any queued watch update")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.trailing, rowsHeight > maxRowsHeight ? 12 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(rowsHeight, maxRowsHeight))
                Text("The lead agent sets these and ymux reminds it at each time. ymux reads a watched pull request, repository's issues or trigger itself and wakes the lead agent only when they change. Saved with the goal. To change one, reply in the discussion.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.borderColor))
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4)
    }
    private func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }
    private func summary(_ check: GoalCheck) -> String {
        (check.polledWatch.map { "watching " + $0.label + " (" + PullRequestWatchRow.word($0.watch.status) + ") · " }
            ?? check.scriptTrigger.map { "trigger " + $0.name + " (" + (triggerApproval(check) == "waiting_for_approval" ? "waiting for approval" : "not running") + ") · " } ?? "") + timing(check)
    }
    private func timing(_ check: GoalCheck) -> String {
        switch check.state() {
        case .scheduled: return "next " + time(check.nextCheck)
        case .due: return "due since " + time(check.nextCheck) + (blockers.isEmpty ? "" : " · waiting for " + blockers.formatted(.list(type: .and)))
        case .askedLead: return "lead asked to check"
        }
    }
    private func detail(_ check: GoalCheck) -> String {
        switch check.state() {
        case .scheduled: return "Next check " + time(check.nextCheck) + " (" + check.nextCheck.formatted(.relative(presentation: .named)) + ")"
        case .due:
            if !blockers.isEmpty { return "Due since " + time(check.nextCheck) + " · ymux asks the lead once " + blockers.formatted(.list(type: .and)) + (blockers.count == 1 ? " finishes" : " finish") }
            return "Due since " + time(check.nextCheck) + " · ymux asks the lead once the goal is active and its lead is free"
        case .askedLead(let at): return "Due " + time(check.nextCheck) + " · ymux asked the lead at " + time(at) + "; waiting for a result or a new time"
        }
    }
}

func watchWakeStatus(_ queuedAt: Date) -> String {
    let time = queuedAt.formatted(date: Calendar.current.isDateInToday(queuedAt) ? .omitted : .abbreviated, time: .shortened)
    return "Changed at " + time + " · not delivered yet"
}

/// A watched pull request (#257), repository's issues (#279) or script trigger, with how its polls went.
struct PullRequestWatchRow: View {
    let watch: PolledWatch
    let polling: Bool
    /// The last poll, when it was more than 3 intervals ago (#444).
    var staleSince: Date? = nil
    var pendingWake: Date? = nil
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: watch.kind == .issues ? "exclamationmark.circle" : watch.kind == .script ? "bolt" : "arrow.triangle.pull").font(.caption)
            if watch.kind == .script {
                Button(watch.label) { TriggerLinks.show(watch.trigger) }.buttonStyle(.link).font(.caption)
                    .help("Show this trigger in Scheduled goals → Triggers")
            } else if let url = URL(string: watch.url) { Link(watch.key, destination: url).font(.caption) }
            Text("·").font(.caption).foregroundStyle(.secondary)
            status.font(.caption)
            if let staleSince, !polling { Text("· not polled since " + time(staleSince)).font(.caption).foregroundStyle(.orange) }
            if polling { ProgressView().controlSize(.mini) }
        }
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder private var status: some View {
        let last = watch.watch.lastPollAt.map { "last poll " + time($0) } ?? "not polled yet"
        if let pendingWake {
            Text(watchWakeStatus(pendingWake)).foregroundStyle(.orange)
            if case .error(let error) = watch.watch.status {
                Text("· " + error).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            } else {
                Text("· " + last).foregroundStyle(.secondary)
            }
        } else {
            switch watch.watch.status {
            case .waitingForFirstPoll: Text(last).foregroundStyle(.secondary)
            case .unchanged: Text("Unchanged · " + last).foregroundStyle(.secondary)
            case .changed:
                Text((watch.watch.wake == nil ? "Changed · waiting for it to settle · " : "Changed · ") + last).foregroundStyle(.orange)
            case .error(let error): Text("Error · " + last + ": " + error).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            }
        }
    }
    private func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }
    static func word(_ status: LineWatch.Status) -> String {
        switch status {
        case .waitingForFirstPoll: return "not polled yet"
        case .unchanged: return "unchanged"
        case .changed: return "changed"
        case .error: return "error"
        }
    }
}

/// A check waiting on a script trigger that doesn't run: no version of it is approved for the
/// check yet, or the user rejected or revoked it.
struct TriggerWaitingRow: View {
    let wait: TriggerWait
    let approval: String?
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.slash").font(.caption)
            Button(wait.name + (wait.args.isEmpty ? "" : " · " + wait.args.summary)) { TriggerLinks.show(wait.name) }
                .buttonStyle(.link).font(.caption).lineLimit(1).help("Show this trigger in Scheduled goals → Triggers")
            Text("·").font(.caption).foregroundStyle(.secondary)
            Text(text).font(.caption).foregroundStyle(.orange)
        }
        .accessibilityElement(children: .combine)
    }
    private var text: String {
        switch approval {
        case "waiting_for_approval": return "Waiting for your approval"
        case "rejected": return "Rejected; doesn't run"
        case "revoked": return "Revoked; doesn't run"
        case "args_invalid": return "Its args don't fit the approved version"
        case "unknown_trigger": return "No such trigger"
        default: return "Not running yet"
        }
    }
}

/// The reply being written. Keystrokes update `text` without notifying any view;
/// only changes that alter what the composer shows (empty, too long, a reply
/// target) are observed, so typing never waits on unrelated updates (#121).
@Observable @MainActor final class ComposerState {
    @ObservationIgnored private(set) var text = ""
    @ObservationIgnored let attachmentEditor = AttachmentTextEditor.Handle()
    private let recognizesClearCommand: Bool
    private(set) var isClearCommand = false
    init(recognizesClearCommand: Bool = false) { self.recognizesClearCommand = recognizesClearCommand }
    private(set) var isEmpty = true
    /// Empty or only whitespace: nothing to send.
    private(set) var isBlank = true
    private(set) var tooLong = false
    /// Increments when the text changes from outside the editor (a sent reply, an
    /// attachment, a restored draft), telling the editor to show the new text.
    private(set) var replaced = 0
    /// The most characters a message can have.
    static let maxLength = ReplyPaste.limit
    var textBlocker: String? { Self.textBlocker(blank: isBlank, tooLong: tooLong) }
    static func textBlocker(_ text: String) -> String? {
        textBlocker(blank: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, tooLong: text.count > maxLength)
    }
    private static func textBlocker(blank: Bool, tooLong: Bool) -> String? {
        if blank { return "there's nothing to send" }
        if tooLong { return "the message is longer than \(maxLength.formatted()) characters" }
        return nil
    }
    func appendDictation(_ dictated: String) {
        replace(text.isEmpty ? dictated : text + "\n\n" + dictated)
    }
    func typed(_ value: String) { text = value; refresh() }
    func replace(_ value: String) { text = value; replaced += 1; refresh() }
    private func refresh() {
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, long = text.count > Self.maxLength
        if text.isEmpty != isEmpty { isEmpty = text.isEmpty }
        if blank != isBlank { isBlank = blank }
        if long != tooLong { tooLong = long }
        if recognizesClearCommand {
            // The discussion composer stores attachment links in the text itself.
            let clear = ClearConversationCommand.matches(text)
            if clear != isClearCommand { isClearCommand = clear }
        }
    }
}

extension EnvironmentValues {
    /// The request on this page, in either the Inbox card or the compact bar.
    @Entry var inboxItemID: String? = nil
}

/// One composer per goal. The target chip makes the routing explicit: the
/// discussion (recorded, read by the lead agent) or a direct message to one agent.
/// It doesn't observe the coordinator; its parts that show live agent state do.
struct NextComposer: View, Equatable {
    let model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    let goalID: String
    @Environment(\.inboxItemID) private var inboxItemID
    let replyRequest: Int
    let fontSize: Double
    @State private var discussion = ComposerState()
    @State private var direct = ComposerState()
    @State private var action: String?
    @State private var target: String?
    @State private var focused = false
    @State private var holdsLayout = false
    @State private var preview = false
    @State private var importing = false
    @State private var error: String?
    /// Expanded editor height, set by dragging the grip above it; shared by all goals.
    @AppStorage("nextComposerHeight") private var editorHeight = NextComposer.defaultHeight
    @State private var resizeStart: Double?
    @State private var gripHovered = false
    static let defaultHeight = 120.0
    nonisolated static func == (a: NextComposer, b: NextComposer) -> Bool {
        a.goalID == b.goalID && a.replyRequest == b.replyRequest && a.fontSize == b.fontSize && a.model === b.model
    }
    private var current: ComposerState { target == nil ? discussion : direct }
    private var expanded: Bool { focused || holdsLayout || preview || (inboxItemID == nil && !current.isEmpty) }
    var body: some View {
        let current = current
        VStack(alignment: .leading, spacing: 6) {
            if expanded { resizeGrip }
            // The target and the editor share the expanded height. Clearing the target
            // must not resize the discussion from below while Needs You closes above.
            let inset: CGFloat = 4
            VStack(alignment: .leading, spacing: 6) {
                if target == nil, let action {
                    HStack(spacing: 6) {
                        Image(systemName: "arrowshape.turn.up.left").foregroundStyle(theme.attentionColor)
                        // The request as the Needs-you panel shows it, without its Markdown marks.
                        Text(GoalMentionHosts.shared.plain(action, on: model)).lineLimit(1).foregroundStyle(.secondary).help(GoalMentionHosts.shared.plain(action, on: model))
                        Button { self.action = nil; save() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.tertiary).accessibilityLabel("Stop replying to this request")
                    }.font(.caption)
                }
                ZStack(alignment: .topLeading) {
                    if preview {
                        LedgerWebView(html: NextThreadHTML.preview(current.text, theme: theme, fontSize: fontSize), assetDirectory: model.goalLedgerURL(goalID)?.deletingLastPathComponent(), identity: "next-preview-" + goalID, entryCount: 0, onLink: { LocalLinks.openGoalLink($0, model: model, goalID: goalID) }, mentionHost: model, onAction: { _, _, _ in })
                    } else {
                        ComposerEditor(state: current, focused: $focused, holdsLayout: $holdsLayout, fontSize: fontSize, label: target == nil ? "Reply to the discussion" : "Message the agent directly", changed: { if target == nil { save() } }, attachmentPaste: { paste in
                            do { let result = try model.importGoalLedgerPasteboard(goalID, pasteboard: paste.board, reply: paste.reply); error = nil; return result }
                            catch { self.error = error.localizedDescription; throw error }
                        })
                        .id(target == nil ? "discussion" : "direct")
                        if current.isEmpty {
                            ComposerPlaceholder(model: model, target: target, replying: action != nil, fontSize: fontSize)
                        }
                    }
                }
                .frame(height: expanded ? nil : max(30, fontSize * 1.4 + 10))
                .overlay {
                    // A multiline draft would leave a clipped line in the short editor.
                    // Keep the real editor underneath for a single click or ⌘R.
                    if !expanded, !current.isEmpty {
                        HStack(spacing: 8) {
                            Text("Draft").font(.caption).foregroundStyle(theme.attentionColor).fixedSize()
                            Text(verbatim: current.text).font(.system(size: fontSize)).lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .background(theme.surfaceColor)
                        .allowsHitTesting(false)
                    }
                }
                .padding(inset)
                .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
                .overlay(ReplyBoxBorder(focused: focused))
                .keyboardRegion(.reply, outline: false, sendDictation: { send(dictated: $0) })
            }
            .frame(height: expanded ? editorHeight + 2 * inset : nil)
            .animation(.easeOut(duration: 0.15), value: expanded)
            HStack(spacing: 10) {
                ComposerTargetMenu(model: model, goalID: goalID, target: $target, preview: $preview)
                Spacer()
                if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor).lineLimit(1) }
                Toggle(isOn: $preview) { Image(systemName: "eye") }.toggleStyle(.button).buttonStyle(.borderless).help("Preview Markdown").disabled(current.isEmpty && !preview)
                Button { importing = true } label: { Image(systemName: "paperclip") }.buttonStyle(.borderless).help("Attach files")
                ComposerSendButton(model: model, target: target, empty: current.textBlocker != nil, focused: focused, send: { send() })
            }.font(.callout)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .onAppear { load() }
        // The editor stays mounted when Inbox opens on this goal or chooses another of its requests.
        .onChange(of: inboxItemID) { _, item in
            if item != nil { load(); target = nil; preview = false }
        }
        .onChange(of: replyRequest) { _, _ in load(); target = nil; preview = false; focused = true }
        // Opening an empty reply box answers the goal's first open request (#228);
        // ⌘R moves on to the next, and × stops replying to it.
        .onChange(of: focused) { _, now in if now { answerFirstRequestIfEmpty() } }
        // A dictation app's paste (#428): into the box at the cursor, then sent as ⌘↩ sends.
        .onReceive(NotificationCenter.default.publisher(for: .composerDictation)) { note in
            guard let delivery = note.object as? DictationDelivery, current.attachmentEditor.owns(delivery.editor) else { return }
            if let text = delivery.text {
                // The box took focus for this text; it answers the first request before the text is in.
                answerFirstRequestIfEmpty()
                _ = current.attachmentEditor.insertAtCursor(text)
            } else { send() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .composerReload)) { note in if note.object as? String == goalID { load() } }
        .onDisappear { try? model.flushGoalLedgerDrafts() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true, onCompletion: attach)
    }
    /// The paperclip's files, into the box that's showing: the discussion reply or the direct message (#325).
    private func attach(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard urls.count <= 20 else { throw YmuxError.message("Attach up to 20 files at a time") }
            let markdown = try urls.map { try model.importGoalLedgerFile(goalID, url: $0) }.joined(separator: "\n\n")
            let box = current
            if preview || !box.attachmentEditor.insertAttachment(markdown) {
                let text = box.text
                box.replace(text + (text.isEmpty ? "" : "\n\n") + markdown + "\n")
            }
            if target == nil { save() }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    /// An empty reply box that gets focus answers the goal's first open request (#228).
    private func answerFirstRequestIfEmpty() {
        guard target == nil, discussion.isEmpty, !preview, let requests = openRequests else { return }
        let pick = ReplyTargetCycle.opening(current: action, requests: requests)
        if pick != action { action = pick; save() }
    }
    private var openRequests: [String]? {
        guard let goal = workspaceView.goal(goalID), goal.status != "done" else { return nil }
        return goal.humanActions
    }
    /// Why a direct message to `target` can't be sent: its provider can't start work, or it's archived.
    static func agentBlocker(_ model: any WorkspaceHost, target: String?) -> String? {
        guard let agent = target.flatMap({ id in model.view.session(id) }) else { return nil }
        if agent.archived { return "\(model.view.agentName(agent)) is archived" }
        if !model.view.canStartWork(provider: agent.provider) { return "\(model.view.agentName(agent)) can't start work now" }
        return nil
    }
    private func load() {
        let draft = model.goalLedgerDraft(goalID)
        if draft.text != discussion.text { discussion.replace(draft.text) }
        action = draft.action
    }
    /// Stages the draft; the coordinator coalesces the disk write and flushes it on
    /// navigation and quit.
    private func save() { model.stageGoalLedgerDraft(goalID, draft: GoalLedgerDraft(text: discussion.text, action: action)) }
    /// Drag up to make the editor taller, down to shrink it; double-click restores the default.
    /// Measured in global coordinates because the grip itself moves as the editor grows.
    private var resizeGrip: some View {
        Capsule().fill(Color.secondary.opacity(0.35)).frame(width: 36, height: 4)
            .frame(maxWidth: .infinity).frame(height: 8)
            .contentShape(Rectangle())
            .onHover { inside in
                guard inside != gripHovered else { return }
                gripHovered = inside
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .onDisappear { if gripHovered { gripHovered = false; NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = resizeStart ?? editorHeight
                    resizeStart = start
                    editorHeight = min(max(start - value.translation.height, 60), 640)
                }
                .onEnded { _ in resizeStart = nil })
            .onTapGesture(count: 2) { editorHeight = Self.defaultHeight }
            .help("Drag to resize the reply box · double-click to reset")
            .accessibilityLabel("Resize reply box")
            .padding(.top, -6)
    }
    private func send(dictated: String? = nil) {
        let box = current
        let text = dictated ?? box.text
        let recipient = target
        let replyAction = dictated == nil ? action : DictationPaste.replyAction(draftIsEmpty: discussion.isEmpty, current: action, requests: openRequests ?? [])
        let textBlocker = dictated == nil ? box.textBlocker : ComposerState.textBlocker(text)
        let blocker = dictated != nil && preview ? "the reply box is showing a Markdown preview"
            : textBlocker ?? Self.agentBlocker(model, target: recipient)
        if let blocker {
            if dictated != nil { retainDictation(text, in: box, recipient: recipient, replyAction: replyAction, reason: blocker) }
            else { error = "Not sent: " + blocker }
            return
        }
        if let id = recipient {
            // Its `assets/…` links are relative to the goal's discussion folder (#325).
            let delivered = Coordinator.withAttachmentPaths(text, directory: model.goalLedgerURL(goalID)?.deletingLastPathComponent())
            model.ui.perform {
                do {
                    if workspaceView.session(id)?.activeTurn != nil { try await model.steer(id, text: delivered) }
                    else { try await model.send(id, text: delivered) }
                    if dictated == nil, box.text == text { box.replace("") }
                } catch {
                    guard dictated != nil else { throw error }
                    retainDictation(text, in: box, recipient: recipient, replyAction: nil, reason: error.localizedDescription)
                }
            }
        } else {
            do {
                try model.postGoalLedgerReply(goalID, text: text, action: replyAction, clearDraft: dictated == nil)
                if dictated == nil {
                    // Publish the local answer with the editor change, so Needs You,
                    // the sidebar and the discussion all get the same update.
                    if action != nil, model is Coordinator { model.projection.applyIfStale() }
                    box.replace(""); action = nil; preview = false; error = nil
                }
            } catch {
                if dictated != nil { retainDictation(text, in: box, recipient: recipient, replyAction: replyAction, reason: error.localizedDescription) }
                else { self.error = error.localizedDescription }
            }
        }
    }

    private func retainDictation(_ text: String, in box: ComposerState, recipient: String?, replyAction: String?, reason: String) {
        if recipient == nil, box.isEmpty { action = replyAction }
        box.appendDictation(text)
        if recipient == nil { save() }
        if target == recipient {
            preview = false
            error = "Not sent: " + reason
        } else {
            model.ui.errorMessage = "Not sent: " + reason + " The dictated text is in the direct-message draft."
        }
    }
}

extension EditorPaste {
    var reply: ReplyPaste? {
        isDrop ? nil : ReplyPaste(draft: draft, selection: selection, asText: asText, markdown: { self.markdown })
    }
}

/// The text view itself. Typing changes no SwiftUI state: the text view already shows the
/// edit, and the state's text (which isn't observed) takes it, so a key press redraws and
/// lays out nothing else. A re-render compares the text view with the state's text, which
/// is what was typed; only a replacement from outside (a sent reply, an attachment, a
/// restored draft) re-renders the editor to show different text.
struct ComposerEditor: View {
    @Environment(\.inboxItemID) private var inboxItemID
    @Environment(\.workspaceKeyboard) private var keyboard
    @Environment(\.workspaceTheme) private var theme
    let state: ComposerState
    @Binding var focused: Bool
    @Binding var holdsLayout: Bool
    let fontSize: Double
    let label: String
    let changed: () -> Void
    let attachmentPaste: (EditorPaste) throws -> String?
    var body: some View {
        // Observed, so a replacement re-renders the editor and its update shows the new text.
        let _ = state.replaced
        // Esc returns to the previous region and keeps the draft.
        AttachmentTextEditor(text: Binding(get: { state.text }, set: { value in state.typed(value); changed() }), focused: Binding(get: { focused }, set: setFocus), fontSize: fontSize, backgroundColor: .clear, label: label,
                             autohidesScrollers: theme.usesDimLightControls, onEscape: keyboard.map { keyboard in { keyboard.leaveReply(); return true } },
                             handle: state.attachmentEditor, attachmentPaste: attachmentPaste)
    }
    private func setFocus(_ value: Bool) {
        // Losing focus can grow the discussion viewport and move its contents
        // between mouseDown and mouseUp. Hold only the layout, not focus.
        if !value, focused, state.isEmpty || inboxItemID != nil, let window = keyboard?.window as? MouseGestureWindow,
           window.afterMouseGesture({ holdsLayout = false }) {
            holdsLayout = true
        }
        focused = value
    }
}

private struct ComposerPlaceholder: View {
    @Environment(\.workspaceTheme) private var theme
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let target: String?
    let replying: Bool
    let fontSize: Double
    var body: some View {
        let agent = target.flatMap { id in workspaceView.session(id) }
        let text = agent.map { "Message \(workspaceView.agentName($0)) directly…" } ?? (replying ? "Reply to this request…" : "Reply to the discussion…")
        Text(text).font(.system(size: fontSize))
            .foregroundStyle(theme.usesDimLightControls ? AnyShapeStyle(theme.secondaryTextColor) : AnyShapeStyle(.tertiary))
            .padding(.leading, 10).padding(.top, 6).allowsHitTesting(false)
    }
}

private struct ComposerSendButton: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let target: String?
    let empty: Bool
    let focused: Bool
    let send: () -> Void
    var body: some View {
        let agent = target.flatMap { id in workspaceView.session(id) }
        let title = agent?.activeTurn != nil ? "Steer" : "Send"
        Button(title, action: send)
            .keyboardShortcut(focused ? Shortcuts.button(.send) : nil)
            .buttonStyle(.borderedProminent).controlSize(.small)
            .disabled(empty || NextComposer.agentBlocker(model, target: target) != nil)
            .help(Shortcuts.help(title, .send))
    }
}

private struct ComposerTargetMenu: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    let goalID: String
    @Binding var target: String?
    @Binding var preview: Bool
    private struct Choice: Equatable, Identifiable { let id: String; let label: String }
    var body: some View {
        let goalID = goalID
        // The goal's agents as the menu names them, as one query: the menu redraws when a name
        // changes or an agent comes or goes, not when an agent's status does.
        let agents = workspaceView.derived("composerAgents", goalID) { view in
            view.goalCanvasSessions(goalID).filter { !$0.isHistoryOnly }.map { session in
                Choice(id: session.id, label: view.agentName(session) + (session.coordinatorGoalID == nil ? "" : " · " + (session.modelChoice?.model ?? "Codex")))
            }
        }
        let agent = target.flatMap { id in workspaceView.derived("composerTarget", id) { view in view.session(id).map { view.agentName($0) } } }
        Menu {
            Button { target = nil } label: { Label("Discussion", systemImage: "text.bubble") }
            Divider()
            Section("Message an agent directly") {
                ForEach(agents) { choice in
                    Button { target = choice.id; preview = false } label: { Text(choice.label) }
                }
            }
        } label: {
            Text("To: ").foregroundColor(.secondary) + Text(agent.map { $0 + " (direct)" } ?? "Discussion")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .tint(theme.linkColor) // A choice, not the primary action.
        .help(agent == nil ? "Recorded in the discussion; the lead agent reads it" : "Sent straight to this agent's conversation; not recorded in the discussion")
    }
}

/// Text cut to `lineLimit` lines that says whether anything was cut off (#490): a hidden copy laid
/// out whole at the same width gives the height to compare with.
private struct CutOffText<Words: View>: View {
    let words: Words
    let lineLimit: Int?
    let cutOff: (Bool) -> Void
    @State private var shown: CGFloat = 0
    @State private var full: CGFloat = 0
    var body: some View {
        words.lineLimit(lineLimit)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown = $0 }
            .background(alignment: .topLeading) {
                words.lineLimit(nil).fixedSize(horizontal: false, vertical: true).hidden().accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { full = $0 }
            }
            .onChange(of: NeedsYouLayout.isCut(full: full, shown: shown), initial: true) { _, isCut in cutOff(isCut) }
    }
}
