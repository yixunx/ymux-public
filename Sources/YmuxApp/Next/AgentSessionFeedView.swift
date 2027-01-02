import SwiftUI
import AppKit
import YmuxCore
import YmuxProtocol

typealias ToolOutputPresentation = YmuxProtocol.ToolOutputPresentation

/// Tracks which native feed sessions are currently shown in open windows so idle
/// hibernation treats a visible `AgentSessionFeedView` the same as a visible terminal.
@MainActor final class VisibleFeedSessions {
    static let shared = VisibleFeedSessions()
    private var shown: [UUID: String] = [:]
    var sessionIDs: Set<String> { Set(shown.values) }
    func show(_ sessionID: String, token: UUID) { shown[token] = sessionID }
    func hide(token: UUID) { shown.removeValue(forKey: token) }
}

/// Chat UI shows an agent’s conversation, tool calls and requests without an embedded terminal.
/// Reuses its view hierarchy across session switches (no `.id(s.id)`), subscribes only to
/// the active session's `SessionFeedChannel`, and renders assistant prose with TextKit 1.
struct AgentSessionFeedView: View {
    @LiveModel var model: any WorkspaceHost
    let session: Session
    let showsComposer: Bool

    @Environment(\.workspaceWindow) private var workspace
    @StateObject private var fallbackStore = AgentFeedSessionStore()
    @StateObject private var router = AgentFeedActionRouter()
    @StateObject private var scrollController = AgentFeedScrollController()
    @State private var activeKey: String?
    @State private var visibilityToken = UUID()

    init(model: any WorkspaceHost, session: Session, showsComposer: Bool = true) {
        _model = LiveModel(wrappedValue: model)
        self.session = session
        self.showsComposer = showsComposer
    }

    private var store: AgentFeedSessionStore {
        workspace?.feedStore ?? fallbackStore
    }

    private var sessionKey: String {
        "\(ObjectIdentifier(model as AnyObject)):\(session.id)"
    }

    var body: some View {
        let activeStore = store
        let channel = model.liveOutput.feedChannel(for: session.id)
        AgentSessionFeedContent(
            model: model,
            session: session,
            showsComposer: showsComposer,
            sessionKey: sessionKey,
            channel: channel,
            store: activeStore,
            router: router,
            scrollController: scrollController
        )
        .onAppear {
            router.configure(model: model, session: session)
            activeStore.switchActiveSession(from: &activeKey, to: sessionKey, scrollController: scrollController)
            if model is Coordinator {
                VisibleFeedSessions.shared.show(session.id, token: visibilityToken)
            }
        }
        .onChange(of: sessionKey) { _, newKey in
            scrollController.detachTimeline()
            router.configure(model: model, session: session)
            activeStore.switchActiveSession(from: &activeKey, to: newKey, scrollController: scrollController)
            if model is Coordinator {
                VisibleFeedSessions.shared.show(session.id, token: visibilityToken)
            }
        }
        .onDisappear {
            scrollController.detachTimeline()
            activeStore.saveAnchorIfActive(sessionKey, activeKey: activeKey, scrollController: scrollController)
            activeStore.clearTurnOverrides(for: sessionKey)
            activeKey = nil
            VisibleFeedSessions.shared.hide(token: visibilityToken)
        }
    }
}

// MARK: - Per-Session Subscribed Content Shell

private struct AgentSessionFeedContent: View {
    @LiveModel var model: any WorkspaceHost
    let session: Session
    let showsComposer: Bool
    let sessionKey: String
    @ObservedObject var channel: SessionFeedChannel
    @ObservedObject var store: AgentFeedSessionStore
    let router: AgentFeedActionRouter
    @ObservedObject var scrollController: AgentFeedScrollController

    @Environment(\.workspaceTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.agentComposerFill) private var composerFill

    @Environment(\.workspaceWindow) private var workspace
    @StateObject private var renderer = AgentFeedRenderer()
    @Environment(\.workspaceKeyboard) private var keyboard
    @State private var inspection = InspectionNavigation()
    @State private var drawerID = UUID()
    @State private var destination: FeedToolJump?
    @State private var loadingSessionKey: String?
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @State private var narrow = false
    @State private var today = Calendar.current.startOfDay(for: Date())
    @State private var approvalMaxHeight: CGFloat = 272
    @State private var composerFocused: Bool = false
    private var paneHighlight = PaneHighlight()
    @State private var composerHeight: CGFloat = 22
    @FocusState private var findFocused: Bool

    private var fontSize: CGFloat { CGFloat(model.view.state.settings.terminalTextSize) }
    private var workFontSize: CGFloat { max(10, fontSize - 1.5) }
    private var monoFontSize: CGFloat { max(10, fontSize - 2) }
    private var metaFontSize: CGFloat { max(10, fontSize - 2.5) }

    private var uiState: AgentFeedSessionStore.SessionUIState { store.state(for: sessionKey) }
    private var feedState: AgentFeedState { channel.state }
    private var isLoading: Bool { loadingSessionKey == sessionKey }
    private var isReduceMotion: Bool { reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var fallbackMeter: ContextMeter {
        var sample = ContextMeter(used: session.contextTokens, basis: "Latest context reading from the session host")
        sample.threadID = session.threadID
        return sample
    }
    private var freshThreshold: Int? {
        guard !session.archived, let id = session.coordinatorGoalID, let goal = model.view.goal(id),
              goal.managerID == session.id, model.view.startsFreshLead(goal) else { return nil }
        return model.view.freshLeadThreshold(goal)
    }

    private var drawer: Binding<InspectionDrawerState> {
        store.inspection(for: sessionKey, threadID: session.threadID)
    }

    private func dismissInspection() {
        if let keyboard { keyboard.clearLocalHistory(owner: inspection) }
        else { inspection.dismiss() }
    }

    private func inspect(_ target: InspectionTarget) {
        dismissInspection()
        drawer.wrappedValue.focus(target)
        drawerID = UUID() // An explicit link can retarget an already open tab.
        inspection.isOpen = true
    }

    private func reveal(_ visit: InspectionVisit?) {
        destination = nil
        guard let visit else { return }
        let id = visit.tool.id
        guard let index = feedState.items.lastIndex(where: { $0.id == id }) else {
            dismissInspection()
            return
        }
        let count = feedState.items.count - index
        store.update(sessionKey) { state in
            state.inspection.remember(visit)
            state.showFind = false
            state.findQuery = ""
            state.windowState.visibleTurns = max(state.windowState.visibleTurns, count)
            state.windowState.maxBlocks = max(state.windowState.maxBlocks, count)
        }
        destination = FeedToolJump(id)
        keyboard?.localHistory = inspection
    }

    private var pendingRequests: [Attention] {
        model.view.attention.filter { $0.sessionID == session.id }
    }
    private var activeFilterQuery: String {
        uiState.showFind ? uiState.findQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
    private var isFiltering: Bool { !activeFilterQuery.isEmpty }

    private struct Request: Equatable, Sendable {
        let session: String
        let key: AgentFeedSessionStore.BuildCacheKey
    }

    private var request: Request {
        Request(session: sessionKey, key: .init(
            revision: feedState.revision,
            itemCount: feedState.items.count,
            isActiveTurn: session.activeTurn != nil,
            isRemote: model.view.isRemote,
            canOpenRemoteInVSCode: AgentFeedActionRouter.canOpenRemoteInVSCode(model),
            filterQuery: activeFilterQuery,
            visibleTurns: uiState.windowState.visibleTurns,
            maxBlocks: uiState.windowState.maxBlocks,
            locale: locale, timeZone: timeZone, today: today
        ))
    }

    private func render(_ request: Request, requestedAt: ContinuousClock.Instant) {
        router.configure(model: model, session: session)
        let builder = store.builder(for: request.session)
        let items = feedState.items
        let directories = router.attachmentDirectories(for: session)
        // Only truncated local inline output can offer "Open full output".
        // Get the immutable strings here, and validate their lengths off-main.
        let tailTurns = request.key.filterQuery.isEmpty ? request.key.visibleTurns : nil
        let outputs = router.fullOutputCandidates(for: items, tailTurns: tailTurns)
        renderer.request(for: request.session, requestedAt: requestedAt, discussion: workspace?.commands.discussion) {
            try await builder.build(key: request.key, items: items, directories: directories, fullOutputs: outputs)
        }
    }

    var body: some View {
        let requestedAt = ContinuousClock.now
        let snapshot = renderer.snapshot(for: sessionKey)
        VStack(spacing: 0) {
            if let visit = inspection.activeVisit {
                InspectionReturnBar(visit: visit, back: { inspection.isOpen = true },
                                    step: inspection.jump, dismiss: dismissInspection)
                Divider()
            }
            if uiState.showFind {
                findBar(matchCount: snapshot?.result.totalRawMatchCount ?? 0)
                Divider()
            }
            if let snapshot {
                timelineArea(snapshot)
                    .overlay(alignment: .bottom) {
                        ZStack(alignment: .bottom) {
                            if inspection.isOpen {
                                GeometryReader { geo in
                                    InspectionDrawer(host: model, session: session, channel: model.liveOutput.meterChannel(for: session.id),
                                                     fallback: fallbackMeter, fresh: freshThreshold, state: drawer,
                                                     close: dismissInspection, jump: inspection.jump)
                                        .frame(height: geo.size.height * 0.69)
                                        .frame(maxHeight: .infinity, alignment: .bottom)
                                }
                                .id(drawerID)
                                .transition(.move(edge: .bottom))
                            }
                        }
                        .clipped()
                        // A quick Back must mount a fresh drawer, not reverse an
                        // in-flight dismissal with its previous scroll position.
                        .animation(isReduceMotion || inspection.visit != nil ? nil : .easeOut(duration: 0.17), value: inspection.isOpen)
                    }
            } else {
                theme.backgroundColor.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            bottomDock
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { narrow = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            today = Calendar.current.startOfDay(for: Date())
        }
        .onChange(of: request, initial: true) { _, request in render(request, requestedAt: requestedAt) }
        .onDisappear { renderer.cancel(); dismissInspection() }
        .onChange(of: [sessionKey, session.threadID], initial: true) { _, _ in
            dismissInspection()
            store.selectThread(session.threadID, for: sessionKey)
        }
        .onChange(of: inspection.activeVisit) { _, visit in reveal(visit) }
        .onChange(of: snapshot?.result.activeTurnID) { _, _ in
            store.clearTurnOverrides(for: sessionKey)
        }
        .onChange(of: snapshot?.key) { _, _ in scrollController.noteContentMayChange() }
        .background(theme.backgroundColor)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            scrollController.panelHeight = h
            if !pendingRequests.isEmpty {
                let target = max(140, h * 0.40)
                if abs(approvalMaxHeight - target) > 1 {
                    approvalMaxHeight = target
                }
            }
        }
        .task(id: sessionKey) {
            let targetKey = sessionKey
            let targetID = session.id
            let showSpinner = feedState.items.isEmpty
            if showSpinner { loadingSessionKey = targetKey }
            await model.loadSessionFeed(targetID)
            if showSpinner && loadingSessionKey == targetKey {
                loadingSessionKey = nil
            }
        }
        .onChange(of: feedState.revision) { _, _ in
            store.observeAssistantReply(
                items: feedState.items,
                isPinnedToBottom: scrollController.isPinnedToBottom,
                for: sessionKey
            )
            scrollController.noteContentMayChange()
        }
        .onChange(of: scrollController.isPinnedToBottom) { _, pinned in
            if pinned {
                store.clearUnseenReply(for: sessionKey)
            }
        }
        .onChange(of: session.activeTurn != nil) { _, _ in
            scrollController.noteContentMayChange()
        }
        .onChange(of: feedState.steps.isEmpty) { _, _ in
            scrollController.noteContentMayChange()
        }
        .onChange(of: pendingRequests.count) { _, _ in
            scrollController.noteContentMayChange()
        }
        .onChange(of: fontSize) { _, _ in
            scrollController.noteContentMayChange()
        }
        .onChange(of: uiState.showFind) { _, show in
            if show { findFocused = true }
            scrollController.noteContentMayChange()
        }
        .onChange(of: uiState.findQuery) { _, _ in
            scrollController.noteContentMayChange()
        }
        .onAppear {
            store.observeAssistantReply(
                items: feedState.items,
                isPinnedToBottom: scrollController.isPinnedToBottom,
                for: sessionKey
            )
            scrollController.noteContentMayChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentFind)) { note in
            guard let keyboard, note.object as? WorkspaceKeyboard === keyboard else { return }
            openFind()
        }
    }

    // MARK: - Find Bar

    private func findBar(matchCount: Int) -> some View {
        let queryBinding = Binding<String>(
            get: { uiState.findQuery },
            set: { newValue in store.update(sessionKey) { $0.findQuery = newValue } }
        )
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: workFontSize))
                .foregroundStyle(theme.secondaryTextColor)
            TextField("Filter timeline…", text: queryBinding)
                .textFieldStyle(.plain)
                .font(.system(size: max(11, fontSize - 1)))
                .foregroundStyle(theme.textColor)
                .focused($findFocused)
                .onExitCommand { closeFind() }
                .accessibilityIdentifier("feed-find-field")
            if !uiState.findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("\(matchCount) match\(matchCount == 1 ? "" : "es")")
                    .font(.system(size: monoFontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            }
            Button {
                closeFind()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: max(10, fontSize - 3), weight: .semibold))
                    .foregroundStyle(theme.secondaryTextColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close filter")
            .accessibilityIdentifier("feed-find-close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(theme.surfaceColor)
    }

    private func toggleFind() {
        if uiState.showFind { closeFind() } else { openFind() }
    }

    private func openFind() {
        if uiState.showFind { findFocused = true }
        else { store.update(sessionKey) { $0.showFind = true } }
    }

    private func closeFind() {
        if findFocused { keyboard?.focus(.agent) }
        store.update(sessionKey) { s in
            s.showFind = false
            s.findQuery = ""
        }
    }

    // MARK: - Timeline

    private func timelineArea(_ snapshot: AgentFeedBuilder.Snapshot) -> some View {
        let built = snapshot.result
        let window = FeedWindowState(visibleTurns: snapshot.key.visibleTurns, maxBlocks: snapshot.key.maxBlocks)
        let windowed = window.slice(built.turns, isFiltering: !snapshot.key.filterQuery.isEmpty)
        let hasMoreOlder = windowed.hasMoreOlder || built.hasSkippedEarlierContent
        let skippedCount = built.skippedEarlierBlockCount > 0 ? built.skippedEarlierBlockCount : built.skippedEarlierItemCount
        let hiddenLabelCount = windowed.hiddenBlockCount + skippedCount
        scrollController.hasMoreOlderContent = hasMoreOlder
        scrollController.onNearTop = { [store, sessionKey] in
            store.update(sessionKey) { $0.windowState.loadMoreOlder() }
        }

        // Wait for the unfiltered, widened window before revealing the row.
        let jump = snapshot.key.filterQuery.isEmpty && window == uiState.windowState ? destination : nil
        let expandedIDs = uiState.expandedIDs
        let automaticRows = uiState.automaticRows(in: built)
        let automaticGroups = uiState.automaticGroups(in: built)
        let isWaitingApproval = !pendingRequests.isEmpty

        return ZStack(alignment: .bottom) {
            FeedTimelineScroll(controller: scrollController, jump: jump, restore: store.scrollAnchor(for: sessionKey)?.row) {
                VStack(alignment: .leading, spacing: 0) {
                    if hasMoreOlder {
                        Button {
                            scrollController.prepareForPrepend()
                            store.update(sessionKey) { $0.windowState.loadMoreOlder() }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: max(9, metaFontSize - 1)))
                                Text(verbatim: hiddenLabelCount > 0
                                     ? "Load earlier messages (\(hiddenLabelCount) earlier)"
                                     : "Load earlier messages")
                                    .font(.system(size: metaFontSize))
                            }
                            .foregroundStyle(theme.secondaryTextColor)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                        .accessibilityIdentifier("feed-load-earlier")
                    }

                    if windowed.turns.isEmpty {
                        emptyPlaceholder
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(windowed.turns) { turn in
                                let layout = FeedTurnLayout(turn)
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(turn.blocks) { block in
                                        let stamp = snapshot.stamps[block.id] ?? FeedStamp()
                                        if let header = stamp.header {
                                            Text(verbatim: header)
                                                .font(.system(size: max(10, fontSize - 3)).monospacedDigit())
                                                .foregroundStyle(theme.secondaryTextColor)
                                                .frame(maxWidth: .infinity, alignment: .trailing)
                                                .padding(.trailing, 18)
                                                .padding(.bottom, 4)
                                                .padding(.top, layout.gap(before: block))
                                        }
                                        FeedBlockView(
                                            block: block, stamp: stamp, narrow: narrow,
                                            events: built.events,
                                            destination: jump.flatMap { block.containsTool($0.id) ? $0 : nil },
                                            onInspect: inspect,
                                            markdown: snapshot.markdown,
                                            prompts: snapshot.prompts,
                                            fontSize: fontSize,
                                            theme: theme,
                                            highlightQuery: snapshot.key.filterQuery,
                                            expandedIDs: expandedIDs,
                                            autoExpandedGroupIDs: automaticGroups,
                                            autoExpandedRowIDs: automaticRows,
                                            isWaitingForApproval: isWaitingApproval && turn.isActiveTurn,
                                            reduceMotion: isReduceMotion,
                                            router: router,
                                            onToggle: { toggleID in
                                                store.toggleExpanded(toggleID, for: sessionKey,
                                                                     in: renderer.snapshot(for: sessionKey)?.result)
                                                scrollController.noteContentMayChange()
                                            },
                                            onRevealCollapsedHeader: { headerView in
                                                scrollController.prepareRevealCollapsedHeader(headerView)
                                            }
                                        )
                                        .equatable()
                                        .padding(.leading, block.isPrompt ? 0 : block.hasGutter ? 16 : 34)
                                        .padding(.trailing, block.isPrompt ? 0 : 18)
                                        .padding(.top, stamp.header == nil ? layout.gap(before: block) : 0)
                                    }
                                }
                                .padding(.top, turn.id == windowed.turns.first?.id ? 0 : 24)
                            }
                        }
                    }

                    if session.activeTurn != nil && !built.hasInProgressToolInActiveTurn {
                        HStack(spacing: 7) {
                            FeedActivityIndicator(reduceMotion: isReduceMotion, color: theme.workingColor)
                            Text(feedState.activeStatus ?? "Working…")
                                .font(.system(size: workFontSize))
                                .foregroundStyle(theme.textColor)
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 18)
                        .padding(.top, 12)
                        .id("feed-working-tail")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 18)
                .padding(.bottom, 22)
                .background(AgentFeedScrollAttachView(controller: scrollController))
            }

            if !scrollController.isPinnedToBottom {
                Button {
                    store.clearUnseenReply(for: sessionKey)
                    scrollController.scrollToBottom(animated: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: max(9, monoFontSize - 1), weight: .semibold))
                        Text(uiState.hasUnseenReply ? "New reply" : "Latest")
                            .font(.system(size: monoFontSize, weight: .semibold))
                    }
                    .foregroundStyle(theme.textColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(theme.raisedColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.borderColor, lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.25), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feed-latest-button")
                .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var emptyPlaceholder: some View {
        let latest = session.latestOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasGutter = !isFiltering && (model.view.claudeStartProblems[session.id] != nil || (latest.isEmpty && (isLoading || session.activeTurn != nil)))
        VStack(alignment: .leading, spacing: 6) {
            if isFiltering {
                Text("No timeline items match “\(activeFilterQuery)”.")
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            } else if let problem = model.view.claudeStartProblems[session.id] {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: max(10, fontSize - 1)))
                        .frame(width: 11)
                        .foregroundStyle(theme.attentionColor)
                    Text(problem)
                        .font(.system(size: fontSize))
                        .foregroundStyle(theme.attentionColor)
                        .textSelection(.enabled)
                }
            } else if !latest.isEmpty {
                Text(latest)
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.textColor)
                    .textSelection(.enabled)
            } else if isLoading || session.activeTurn != nil {
                HStack(spacing: 7) {
                    FeedActivityIndicator(reduceMotion: isReduceMotion, color: theme.secondaryTextColor)
                    Text(session.activeTurn != nil ? "Connecting to \(session.provider.title)…" : "Loading session…")
                        .font(.system(size: fontSize))
                        .foregroundStyle(theme.secondaryTextColor)
                }
            } else {
                Text("Send a message below to start or continue this \(session.provider.title) session.")
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, hasGutter ? 16 : 34)
        .padding(.trailing, 18)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feed-empty-placeholder")
    }

    // MARK: - Unified Bottom Dock (Approval + Steps + Composer)

    private var bottomDock: some View {
        VStack(spacing: 0) {
            Divider()
            approvalSection
            if !feedState.steps.isEmpty {
                AgentStepsDockBar(
                    steps: feedState.steps,
                    activeStatus: feedState.activeStatus,
                    fontSize: fontSize,
                    expanded: Binding(
                        get: { uiState.stepsExpanded },
                        set: { next in store.update(sessionKey) { $0.stepsExpanded = next } }
                    )
                )
                Divider()
            }
            if showsComposer {
                composerBox
            } else {
                HStack(spacing: 12) {
                    utilityControls
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("feed-utility-bar")
            }
        }
        .background(theme.backgroundColor)
    }

    @ViewBuilder
    private var approvalSection: some View {
        if !pendingRequests.isEmpty {
            let place = model.view.requestPlace(session)
            let elsewhere = place == .panel ? [] : pendingRequests.filter(\.isAnsweredInCard)
            let inlineRequests = pendingRequests.filter { $0.card.map { place == .panel && !$0.inTerminal } ?? true }
            if !elsewhere.isEmpty {
                let questions = elsewhere.allSatisfy { !($0.card?.questions.isEmpty ?? true) }
                let what = questions ? "Waiting for your answer" : "Waiting for approval"
                let targetLabel = place == .needsYou ? "Needs you" : "the discussion"
                HStack(spacing: 7) {
                    Image(systemName: questions ? "questionmark.bubble" : "checkmark.shield")
                        .font(.system(size: max(11, fontSize - 1), weight: .semibold))
                        .foregroundStyle(theme.attentionColor)
                    Text("\(what) in \(targetLabel)")
                        .font(.system(size: max(11, fontSize - 1), weight: .medium))
                        .foregroundStyle(theme.textColor)
                        .lineLimit(1)
                    if elsewhere.count > 1 {
                        Text("(\(elsewhere.count))")
                            .font(.system(size: max(11, fontSize - 1)))
                            .foregroundStyle(theme.secondaryTextColor)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(theme.attentionColor.opacity(0.12))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("feed-approval-strip")
                Divider()
            }
            if !inlineRequests.isEmpty {
                let _ = approvalMaxHeight
                let maxApprovalHeight = max(140, scrollController.panelHeight * 0.40)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(inlineRequests) { req in
                            AttentionView(model: model, request: req, region: .agent)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .frame(maxHeight: maxApprovalHeight)
                .fixedSize(horizontal: false, vertical: true)
                .background(theme.attentionColor.opacity(0.06))
                .accessibilityIdentifier("feed-standalone-approvals")
                Divider()
            }
        }
    }

    private var canSend: Bool {
        !uiState.sending
            && !session.archived
            && !session.isHistoryOnly
            && model.view.canStartWork(provider: session.provider)
            && !uiState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var composerBox: some View {
        let border = paneHighlight.chatBorder(focused: composerFocused, theme: theme)
        let draftBinding = Binding<String>(
            get: { uiState.draft },
            set: { newValue in store.update(sessionKey) { $0.draft = newValue } }
        )
        let placeholder = session.activeTurn != nil ? "Steer \(session.provider.title)…" : "Message \(session.provider.title)…"
        let isDisabled = uiState.sending || session.archived || session.isHistoryOnly
        let minEditorHeight = ceil(fontSize * 1.35 + 4)

        return VStack(alignment: .leading, spacing: 6) {
            if let err = uiState.composerError {
                Text(err)
                    .font(.system(size: workFontSize))
                    .foregroundStyle(theme.dangerColor)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .top, spacing: 9) {
                    HarnessGlyph(provider: session.provider)
                        .foregroundStyle(theme.secondaryTextColor)
                        .frame(width: 18, height: 18)
                        .padding(.top, max(0, (minEditorHeight - 18) / 2))
                        .accessibilityHidden(true)

                    ZStack(alignment: .topLeading) {
                        AgentFeedComposerEditor(
                            text: draftBinding,
                            isFocused: $composerFocused,
                            measuredHeight: $composerHeight,
                            fontSize: fontSize,
                            textColor: NSColor(themeHex: theme.color(.text)),
                            isDisabled: isDisabled,
                            placeholder: placeholder,
                            canSend: { canSend },
                            onSubmit: { submitComposer() }
                        )
                        .frame(height: max(minEditorHeight, composerHeight))

                        if uiState.draft.isEmpty {
                            Text(placeholder)
                                .font(.system(size: fontSize))
                                .foregroundStyle(theme.mutedTextColor)
                                .padding(.top, 2)
                                .allowsHitTesting(false)
                        }
                    }
                }

                HStack(spacing: 12) {
                    utilityControls

                    Spacer(minLength: 4)

                    if let sendKeys = Shortcuts.keys(.send) {
                        // At minimum width, keep the context reading legible beside Auto and Stop.
                        ViewThatFits(in: .horizontal) {
                            Text(sendKeys)
                                .font(.system(size: metaFontSize))
                                .foregroundStyle(theme.mutedTextColor)
                            Color.clear.frame(width: 0, height: 0)
                        }
                        .layoutPriority(-1)
                        .accessibilityHidden(true)
                    }

                    if session.activeTurn != nil {
                        Button {
                            let targetKey = sessionKey
                            let targetSessionID = session.id
                            let targetModel = model
                            Task {
                                do {
                                    try await targetModel.interrupt(targetSessionID)
                                } catch {
                                    store.update(targetKey) { $0.composerError = error.localizedDescription }
                                }
                            }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(theme.raisedColor)
                                    .frame(width: 24, height: 24)
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(theme.textColor)
                                    .frame(width: 8, height: 8)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Stop current turn")
                        .accessibilityLabel("Stop")
                        .accessibilityIdentifier("feed-stop-button")
                    }

                    Button {
                        submitComposer()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(canSend ? theme.textColor : theme.raisedColor)
                                .frame(width: 24, height: 24)
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(canSend ? theme.backgroundColor : theme.secondaryTextColor)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help(Shortcuts.help(session.activeTurn != nil ? "Steer turn" : "Send message", .send))
                    .accessibilityLabel(session.activeTurn != nil ? "Steer" : "Send")
                    .accessibilityIdentifier("feed-send-button")
                }
            }
            .padding(.top, 9)
            .padding(.horizontal, 11)
            .padding(.bottom, 7)
            .background(composerFill ?? theme.surfaceColor, in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(border.color, lineWidth: border.width)
            )
            .padding(.top, uiState.composerError == nil ? 10 : 2)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private var utilityControls: some View {
        if session.readOnly || session.provider == .agy {
            Text(session.readOnly ? "Read-only" : "Auto")
                .font(.system(size: metaFontSize))
                .foregroundStyle(session.readOnly ? theme.attentionColor : theme.mutedTextColor)
        }

        FeedMeter(channel: model.liveOutput.meterChannel(for: session.id), fallback: fallbackMeter, fresh: freshThreshold) {
            if inspection.isOpen { dismissInspection() } else { inspection.isOpen = true }
        }
        .font(.system(size: metaFontSize))

        Button {
            toggleFind()
        } label: {
            Text("Filter")
                .font(.system(size: metaFontSize))
                .foregroundStyle(uiState.showFind ? theme.linkColor : theme.mutedTextColor)
        }
        .buttonStyle(.plain)
        .help("Filter timeline (⌘F)")
        .accessibilityLabel("Filter timeline")
        .accessibilityIdentifier("feed-filter-button")
    }

    private func submitComposer() {
        let targetKey = sessionKey
        let targetSessionID = session.id
        let targetModel = model
        let text = store.state(for: targetKey).draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }

        store.update(targetKey) { s in
            s.draft = ""
            s.sending = true
            s.composerError = nil
            s.hasUnseenReply = false
        }
        scrollController.scrollToBottom(animated: false)

        Task {
            do {
                _ = try await targetModel.promptSession(targetSessionID, text: text, steers: true)
            } catch {
                store.update(targetKey) { s in
                    if s.draft.isEmpty { s.draft = text }
                    s.composerError = error.localizedDescription
                }
            }
            store.update(targetKey) { $0.sending = false }
        }
    }
}

// MARK: - Segmented Steps Dock Bar (default collapsed, no spinner)

private struct AgentStepsDockBar: View {
    let steps: [AgentFeedStep]
    let activeStatus: String?
    let fontSize: CGFloat
    @Binding var expanded: Bool
    @Environment(\.workspaceTheme) private var theme

    private var workFontSize: CGFloat { max(10, fontSize - 1.5) }
    private var doneCount: Int { steps.filter { $0.status == .done }.count }
    private var currentStepTitle: String {
        if let active = steps.first(where: { $0.status == .inProgress }) {
            return active.title
        }
        if let status = activeStatus, !status.isEmpty {
            return status
        }
        if !steps.isEmpty && steps.allSatisfy({ $0.status == .done || $0.status == .skipped }) {
            return "Done"
        }
        return steps.first(where: { $0.status == .pending })?.title ?? "Steps"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 9) {
                    // Segmented progress bar (no spinner)
                    HStack(spacing: 2) {
                        ForEach(steps) { step in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(segmentColor(step.status))
                                .frame(width: 11, height: 4)
                        }
                    }
                    .accessibilityHidden(true)

                    Text(verbatim: "\(doneCount) of \(steps.count)")
                        .font(.system(size: workFontSize).monospacedDigit())
                        .foregroundStyle(theme.secondaryTextColor)
                        .fixedSize()

                    Text(currentStepTitle)
                        .font(.system(size: workFontSize))
                        .foregroundStyle(theme.textColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: max(9, fontSize - 4), weight: .semibold))
                        .foregroundStyle(theme.mutedTextColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-steps-header")

            if expanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(steps) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            stepGlyph(step.status)
                                .frame(width: 11, alignment: .center)
                            Text(step.title)
                                .font(.system(size: workFontSize, weight: step.status == .inProgress ? .medium : .regular))
                                .foregroundStyle(stepTextColor(step.status))
                                .strikethrough(step.status == .skipped)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 1)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-steps-bar")
    }

    private func segmentColor(_ status: AgentFeedStep.Status) -> Color {
        switch status {
        case .done: return theme.secondaryTextColor
        case .inProgress: return theme.textColor
        case .failed: return theme.dangerColor
        case .pending, .skipped: return theme.borderColor
        }
    }

    @ViewBuilder
    private func stepGlyph(_ status: AgentFeedStep.Status) -> some View {
        switch status {
        case .done:
            Text("✓")
                .font(.system(size: workFontSize))
                .foregroundStyle(theme.mutedTextColor)
        case .inProgress:
            Text("●")
                .font(.system(size: max(8, workFontSize - 2)))
                .foregroundStyle(theme.textColor)
        case .pending:
            Text("○")
                .font(.system(size: max(8, workFontSize - 2)))
                .foregroundStyle(theme.mutedTextColor)
        case .failed:
            Text("✕")
                .font(.system(size: workFontSize, weight: .semibold))
                .foregroundStyle(theme.dangerColor)
        case .skipped:
            Text("–")
                .font(.system(size: workFontSize))
                .foregroundStyle(theme.mutedTextColor)
        }
    }

    private func stepTextColor(_ status: AgentFeedStep.Status) -> Color {
        switch status {
        case .inProgress: return theme.textColor
        case .failed: return theme.dangerColor
        case .done, .pending, .skipped: return theme.secondaryTextColor
        }
    }
}

// MARK: - Feed Block Renderer (Equatable for minimal re-renders)

// Compute after slicing. The first visible block may be halfway through a turn.
struct FeedTurnLayout {
    private var gaps: [String: CGFloat] = [:]

    init(_ turn: FeedTurn) {
        var previousTool = false
        for block in turn.blocks {
            gaps[block.id] = block.id == turn.blocks.first?.id ? 0 : previousTool && block.isTool ? 1 : 12
            previousTool = block.isTool
        }
    }

    func gap(before block: FeedBlock) -> CGFloat { gaps[block.id] ?? 0 }
}

extension FeedBlock {
    var isPrompt: Bool { if case .user = self { return true }; return false }
    var isTool: Bool {
        switch self { case .workGroup, .singleWork: return true; default: return false }
    }
    var hasGutter: Bool {
        switch self { case .background, .status: return true; default: return isTool }
    }
    func containsTool(_ id: String) -> Bool {
        switch self {
        case .singleWork(let row): return row.id == id
        case .background(let key, _, _, _, _): return key == id
        case .workGroup(let group): return group.rows.contains { $0.id == id }
        default: return false
        }
    }
}

struct FeedBlockView: View, Equatable {
    let block: FeedBlock
    var stamp = FeedStamp()
    var narrow = false
    let events: [String: AgentFeedItem]
    nonisolated private var event: AgentFeedItem? { events[block.id] }
    var destination: FeedToolJump? = nil
    let onInspect: (InspectionTarget) -> Void
    let markdown: [String: [FeedMarkdown.Segment]]
    var prompts: [String: FeedMarkdown.Prompt] = [:]
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let expandedIDs: Set<String>
    let autoExpandedGroupIDs: Set<String>
    let autoExpandedRowIDs: Set<String>
    let isWaitingForApproval: Bool
    let reduceMotion: Bool
    let router: AgentFeedActionRouter
    let onToggle: (String) -> Void
    var onRevealCollapsedHeader: (NSView) -> Void = { _ in }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // Work rows retain the entire AgentFeedItem (including all diagnostics).
        // Status and compaction blocks are projections, so compare their source as well.
        guard lhs.block == rhs.block, lhs.destination === rhs.destination,
              lhs.stamp == rhs.stamp, lhs.narrow == rhs.narrow,
              (lhs.events.isEmpty && rhs.events.isEmpty || lhs.event == rhs.event),
              lhs.fontSize == rhs.fontSize,
              lhs.theme == rhs.theme,
              lhs.highlightQuery == rhs.highlightQuery,
              lhs.isWaitingForApproval == rhs.isWaitingForApproval,
              lhs.reduceMotion == rhs.reduceMotion else {
            return false
        }
        // Only compare expansion keys relevant to this block!
        switch lhs.block {
        case .user(let id, _, _):
            return ["prompt:", "context:"].allSatisfy {
                lhs.expandedIDs.contains($0 + id) == rhs.expandedIDs.contains($0 + id)
            }
        case .assistant, .background, .compaction, .status:
            return true
        case .singleWork(let row):
            return Self.rowExpansionStateEqual(row.id, lhs: lhs, rhs: rhs)
        case .workGroup(let group):
            if (lhs.expandedIDs.contains(group.id) || lhs.autoExpandedGroupIDs.contains(group.id))
                != (rhs.expandedIDs.contains(group.id) || rhs.autoExpandedGroupIDs.contains(group.id)) {
                return false
            }
            for row in group.rows {
                if !Self.rowExpansionStateEqual(row.id, lhs: lhs, rhs: rhs) {
                    return false
                }
            }
            return true
        }
    }

    private nonisolated static func rowExpansionStateEqual(_ rowID: String, lhs: Self, rhs: Self) -> Bool {
        let lOpen = lhs.expandedIDs.contains(rowID) || lhs.autoExpandedRowIDs.contains(rowID)
        let rOpen = rhs.expandedIDs.contains(rowID) || rhs.autoExpandedRowIDs.contains(rowID)
        if lOpen != rOpen { return false }
        let allKey = "all:" + rowID
        if lhs.expandedIDs.contains(allKey) != rhs.expandedIDs.contains(allKey) { return false }
        let argsKey = "args:" + rowID
        return lhs.expandedIDs.contains(argsKey) == rhs.expandedIDs.contains(argsKey)
    }

    private var workFontSize: CGFloat { max(10, fontSize - 1.5) }
    private var metaFontSize: CGFloat { max(10, fontSize - 2.5) }

    var body: some View {
        switch block {
        case .user, .singleWork, .workGroup:
            content
        case .assistant where narrow:
            VStack(alignment: .trailing, spacing: 3) {
                column
                content
            }
        default:
            HStack(alignment: .top, spacing: 12) {
                content.frame(maxWidth: .infinity, alignment: .leading)
                column.padding(.top, 2)
            }
        }
    }

    private var column: some View {
        FeedTimestampColumn(stamp: stamp, fontSize: fontSize, theme: theme)
    }

    @ViewBuilder private var content: some View {
        switch block {
        case .user(let id, let item, let presentation):
            if let prompt = prompts[presentation.cleanedText] {
                FeedUserBlockView(
                    presentation: presentation, prompt: prompt, raw: item.text,
                    expanded: expandedIDs.contains("prompt:" + id),
                    contextExpanded: expandedIDs.contains("context:" + id),
                    togglePrompt: { onToggle("prompt:" + id) },
                    toggleContext: { onToggle("context:" + id) },
                    fontSize: fontSize, theme: theme, highlightQuery: highlightQuery, router: router
                )
            }
        case .assistant(_, let text, _):
            if let parsed = markdown[text] {
                AgentFeedMarkdownView(
                    text: text, parsed: parsed, fontSize: fontSize, theme: theme,
                    highlightQuery: highlightQuery, remote: router.isRemote,
                    onOpenLink: { [router] url in router.openMarkdownLink(url) }
                )
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        case .singleWork(let row):
            FeedWorkRowView(
                row: row, stamp: stamp,
                jump: destination?.id == row.id ? destination : nil,
                fontSize: fontSize,
                theme: theme,
                highlightQuery: highlightQuery,
                isExpanded: expandedIDs.contains(row.id) || autoExpandedRowIDs.contains(row.id),
                showAllOutputLines: expandedIDs.contains("all:" + row.id),
                showAllArgLines: expandedIDs.contains("args:" + row.id),
                isWaitingForApproval: isWaitingForApproval,
                reduceMotion: reduceMotion,
                router: router,
                onToggleRow: { onToggle(row.id) },
                onToggleAllLines: { onToggle("all:" + row.id) },
                onToggleAllArgLines: { onToggle("args:" + row.id) }
            )

        case .workGroup(let group):
            FeedWorkGroupView(
                group: group,
                stamp: stamp,
                narrow: narrow,
                destination: destination,
                fontSize: fontSize,
                theme: theme,
                highlightQuery: highlightQuery,
                expandedIDs: expandedIDs,
                autoExpandedGroupIDs: autoExpandedGroupIDs,
                autoExpandedRowIDs: autoExpandedRowIDs,
                isWaitingForApproval: isWaitingForApproval,
                reduceMotion: reduceMotion,
                router: router,
                onToggle: onToggle,
                onRevealCollapsedHeader: onRevealCollapsedHeader
            )
            .onChange(of: destination, initial: true) { _, id in
                if let id, !id.didScroll, !expandedIDs.contains(group.id), !autoExpandedGroupIDs.contains(group.id) {
                    onToggle(group.id)
                }
            }

        case .background(_, let title, let subtitle, let status, _):
            HStack(spacing: 7) {
                if status == .completed {
                    Text("✓")
                        .font(.system(size: workFontSize))
                        .foregroundStyle(theme.secondaryTextColor)
                        .frame(width: 11, alignment: .center)
                } else if status == .failed {
                    Text("✕")
                        .font(.system(size: workFontSize, weight: .semibold))
                        .foregroundStyle(theme.dangerColor)
                        .frame(width: 11, alignment: .center)
                } else {
                    FeedActivityIndicator(reduceMotion: reduceMotion, color: theme.secondaryTextColor)
                }
                Text("Background task")
                    .lineLimit(1).layoutPriority(1)
                    .font(.system(size: workFontSize))
                    .foregroundStyle(theme.secondaryTextColor)
                FeedHighlightText.text(title, query: highlightQuery, highlightColor: theme.attentionColor.opacity(0.38))
                    .font(.system(size: workFontSize, weight: .medium))
                    .foregroundStyle(theme.textColor)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: workFontSize))
                        .foregroundStyle(theme.secondaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { if let destination { FeedToolDestination(jump: destination) } }

        case .compaction(let id, _, _) where event?.hasSummary == true:
            Button { onInspect(.init(tab: "instructions", document: id)) } label: {
                HStack(spacing: 8) {
                    Rectangle().fill(theme.borderColor).frame(height: 1)
                    Text([event?.title, event?.subtitle, "Summary ›"].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: metaFontSize)).foregroundStyle(theme.linkColor)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                    Rectangle().fill(theme.borderColor).frame(height: 1)
                }
            }.buttonStyle(.plain)
        case .compaction(_, let label, _):
            HStack(spacing: 10) {
                Rectangle().fill(theme.borderColor).frame(height: 1)
                Text(label)
                    .font(.system(size: metaFontSize).monospacedDigit())
                    .foregroundStyle(theme.mutedTextColor)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                Rectangle().fill(theme.borderColor).frame(height: 1)
            }
            .frame(maxWidth: .infinity)

        case .status(_, let text, _, _) where event?.cacheDrop != nil || event?.receipt != nil:
            Button { onInspect(.init(tab: "calls", turn: event?.cacheDrop?.turnID ?? event?.receipt?.turnID)) } label: {
                HStack(spacing: 8) {
                    if event?.cacheDrop != nil { Rectangle().fill(theme.borderColor).frame(height: 1) }
                    Text(verbatim: text).font(.system(size: metaFontSize).monospacedDigit())
                        .foregroundStyle(event?.cacheDrop == nil ? theme.mutedTextColor : theme.attentionColor)
                        .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                    if event?.cacheDrop != nil { Rectangle().fill(theme.borderColor).frame(height: 1) }
                }
            }
            .buttonStyle(.plain)
            .help(event?.cacheDrop?.explanation ?? (event?.receipt?.costReported == false ? "Show calls · estimated cost" : "Show calls"))
        case .status(_, let text, let isError, _):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: isError ? "exclamationmark.triangle" : "info.circle")
                    .font(.system(size: max(10, fontSize - 1)))
                    .frame(width: 11)
                    .foregroundStyle(isError ? theme.dangerColor : theme.secondaryTextColor)
                FeedHighlightText.text(text, query: highlightQuery, highlightColor: theme.attentionColor.opacity(0.38))
                    .font(.system(size: max(10, fontSize - 1)))
                    .foregroundStyle(isError ? theme.dangerColor : theme.secondaryTextColor)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension FeedWorkGroup {
    func collapsedRows(expandedIDs: Set<String>) -> [FeedWorkRow] {
        // On Mac a collapsed active group was explicitly closed. Surface edits and
        // pinned tools, but don't float running tools back out below its header.
        let surfaced = Set(surfacedCollapsedRowIDs)
        return rows.filter { row in
            (row.diff != nil && surfaced.contains(row.id)) || (expandedIDs.contains(row.id) && expandedIDs.contains("keep:" + row.id))
        }
    }
}

private struct FeedWorkGroupView: View {
    let group: FeedWorkGroup
    let stamp: FeedStamp
    let narrow: Bool
    let destination: FeedToolJump?
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let expandedIDs: Set<String>
    let autoExpandedGroupIDs: Set<String>
    let autoExpandedRowIDs: Set<String>
    let isWaitingForApproval: Bool
    let reduceMotion: Bool
    let router: AgentFeedActionRouter
    let onToggle: (String) -> Void
    let onRevealCollapsedHeader: (NSView) -> Void

    @State private var railHovering = false
    @State private var headerAnchor = FeedGroupHeaderAnchorBox()

    private var workFontSize: CGFloat { max(10, fontSize - 1.5) }
    private var metaFontSize: CGFloat { max(10, fontSize - 2.5) }
    private var indent: CGFloat { narrow ? 12 : 18 }
    private var railTop: CGFloat { max(20, (workFontSize * 1.6).rounded()) }

    private func groupLabel(open: Bool, metric: String?) -> some View {
        let title = open || group.collapsedSummary.isEmpty ? group.expandedSummary : group.collapsedSummary
        let summary = Text(verbatim: title)
            .font(.system(size: workFontSize, weight: open ? .medium : .regular))
            .foregroundStyle(open ? theme.textColor : theme.secondaryTextColor)
            .lineLimit(1)
        let hasMetrics = group.failureCount > 0 || metric != nil
        let hasFacts = hasMetrics || stamp.arrow != nil
        let metrics = HStack(spacing: 7) {
            if group.failureCount > 0 {
                Text(verbatim: "\(group.failureCount) failed")
                    .font(.system(size: workFontSize))
                    .foregroundStyle(theme.dangerColor)
                    .fixedSize()
            }
            if let metric {
                Text(metric).monospacedDigit().font(.system(size: metaFontSize))
                    .foregroundStyle(theme.secondaryTextColor).fixedSize()
            }
        }
        let arrow = Group {
            if let arrow = stamp.arrow {
                Text(verbatim: arrow)
                    .font(.system(size: max(10, fontSize - 3)).monospacedDigit())
                    .foregroundStyle(theme.secondaryTextColor)
                    .fixedSize()
                    .help(stamp.arrowHelp ?? "")
            }
        }
        let factsRow = ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                if hasMetrics { metrics }
                arrow
            }
            VStack(alignment: .leading, spacing: 3) {
                if hasMetrics { metrics }
                arrow
            }
        }

        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: open ? "chevron.down" : "chevron.right")
                .font(.system(size: max(8, workFontSize - 3.5), weight: .semibold))
                .foregroundStyle(railHovering ? theme.textColor : theme.mutedTextColor)
                .frame(width: 11)
            if narrow && open {
                if hasFacts {
                    VStack(alignment: .leading, spacing: 3) {
                        summary
                        factsRow
                    }
                } else {
                    summary
                }
            } else {
                // At the minimum panel width keep at least a few words of the summary.
                // Move the facts below it before letting either clock or a metric clip.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        summary.frame(minWidth: workFontSize * 6, idealWidth: workFontSize * 6, alignment: .leading)
                        if hasMetrics { metrics }
                        arrow
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        summary
                        if hasFacts { factsRow }
                    }
                }
            }
            Spacer(minLength: 0)
            FeedTimestampColumn(stamp: stamp, fontSize: fontSize, theme: theme)
        }
        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
        .contentShape(Rectangle())
    }

    var body: some View {
        let metrics = GroupMetrics(group.rows)
        let isGroupOpen = expandedIDs.contains(group.id) || autoExpandedGroupIDs.contains(group.id)
        let willCollapse = isGroupOpen && highlightQuery.isEmpty
        let visibleRows = isGroupOpen ? group.rows : group.collapsedRows(expandedIDs: expandedIDs)

        VStack(alignment: .leading, spacing: 1) {
            Button {
                onToggle(group.id)
            } label: {
                groupLabel(open: isGroupOpen, metric: metrics.label)
            }
            .buttonStyle(.plain)
            .background(FeedGroupHeaderAnchor(groupID: group.id, box: headerAnchor))
            .accessibilityIdentifier("feed-group-\(group.id)")

            if !visibleRows.isEmpty {
                // Only the children are lazy. The header anchor and continuous
                // rail stay mounted even when neither end is on screen. Each
                // item (including its optional date) is one lazy layout child.
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(visibleRows) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            if let header = stamp.rows[row.id]?.header {
                                Text(verbatim: header)
                                    .font(.system(size: max(10, fontSize - 3)).monospacedDigit())
                                    .foregroundStyle(theme.secondaryTextColor)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            FeedWorkRowView(
                                row: row, stamp: stamp.rows[row.id] ?? FeedStamp(),
                                split: isGroupOpen ? metrics.split[row.id] : nil,
                                jump: destination?.id == row.id ? destination : nil,
                                fontSize: fontSize,
                                theme: theme,
                                highlightQuery: highlightQuery,
                                isExpanded: expandedIDs.contains(row.id) || (isGroupOpen && autoExpandedRowIDs.contains(row.id)),
                                showAllOutputLines: expandedIDs.contains("all:" + row.id),
                                showAllArgLines: expandedIDs.contains("args:" + row.id),
                                isWaitingForApproval: isWaitingForApproval,
                                reduceMotion: reduceMotion,
                                router: router,
                                onToggleRow: { [onToggle, id = row.id] in onToggle(id) },
                                onToggleAllLines: { [onToggle, id = row.id] in onToggle("all:" + id) },
                                onToggleAllArgLines: { [onToggle, id = row.id] in onToggle("args:" + id) }
                            )
                            .equatable()
                        }
                        .background {
                            GeometryReader { geo in
                                Color.clear.preference(key: FeedRowFrames.self, value: [row.id: geo.frame(in: .scrollView)])
                            }
                        }
                    }
                }
                .padding(.leading, indent)
                .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
            if !visibleRows.isEmpty {
                FeedGroupRail(
                    groupID: group.id,
                    partial: !isGroupOpen,
                    rowCount: group.rows.count,
                    hitWidth: indent - 1,
                    ink: theme.mutedTextColor,
                    hoverInk: theme.secondaryTextColor,
                    hovering: $railHovering
                ) {
                    if willCollapse, let headerView = headerAnchor.view {
                        onRevealCollapsedHeader(headerView)
                    }
                    onToggle(group.id)
                }
                .padding(.top, railTop)
                .padding(.bottom, 11)
            }
        }
        .onChange(of: visibleRows.isEmpty) { _, empty in
            if empty { railHovering = false }
        }
    }
}

@MainActor private final class FeedGroupHeaderAnchorBox {
    weak var view: NSView?
}

final class FeedGroupHeaderAnchorView: NSView {
    var groupID: String = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct FeedGroupHeaderAnchor: NSViewRepresentable {
    let groupID: String
    let box: FeedGroupHeaderAnchorBox

    func makeNSView(context: Context) -> FeedGroupHeaderAnchorView {
        let view = FeedGroupHeaderAnchorView()
        view.groupID = groupID
        box.view = view
        return view
    }

    func updateNSView(_ view: FeedGroupHeaderAnchorView, context: Context) {
        view.groupID = groupID
        box.view = view
    }
}

final class FeedGroupRailHitView: NSView {
    var groupID: String = ""
    var onHoverChange: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var isPressed = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            isPressed = false
            onHoverChange?(false)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isPressed = false
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onHoverChange?(false)
            onClick?()
        }
    }
}

private struct FeedGroupRailHitTarget: NSViewRepresentable {
    let groupID: String
    let tooltip: String
    let onHoverChange: (Bool) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> FeedGroupRailHitView {
        let view = FeedGroupRailHitView()
        update(view)
        return view
    }

    func updateNSView(_ view: FeedGroupRailHitView, context: Context) {
        update(view)
    }

    private func update(_ view: FeedGroupRailHitView) {
        view.groupID = groupID
        if view.toolTip != tooltip { view.toolTip = tooltip }
        view.onHoverChange = onHoverChange
        view.onClick = onClick
    }
}

private struct FeedGroupRail: View {
    let groupID: String
    let partial: Bool
    let rowCount: Int
    let hitWidth: CGFloat
    let ink: Color
    let hoverInk: Color
    @Binding var hovering: Bool
    let toggle: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tooltip = partial ? "Show all \(rowCount) steps" : "Collapse group"
        ZStack(alignment: .topLeading) {
            FeedGroupRailLine()
                .stroke(
                    hovering ? hoverInk : ink.opacity(contrast == .increased ? 1 : 0.55),
                    style: StrokeStyle(lineWidth: hovering ? 2 : 1, dash: partial ? [2, 3] : [])
                )
                .allowsHitTesting(false)
            FeedGroupRailHitTarget(
                groupID: groupID,
                tooltip: tooltip,
                onHoverChange: { hovering = $0 },
                onClick: toggle
            )
        }
        .frame(width: hitWidth)
        .frame(maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}

private struct FeedGroupRailLine: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.height > 0 else { return Path() }
        return Path { path in
            path.move(to: CGPoint(x: 5.5, y: rect.minY))
            path.addLine(to: CGPoint(x: 5.5, y: rect.maxY))
        }
    }
}

/// Reserve the widest clock at this text size. No date parsing or measuring on each update.
struct FeedTimestampColumn: View {
    let stamp: FeedStamp
    let fontSize: CGFloat
    let theme: WorkspaceTheme

    var body: some View {
        let clock = Text(verbatim: stamp.short)
            .foregroundStyle(theme.secondaryTextColor)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stamp.full ?? "Time not recorded")
            .help(stamp.full ?? "Time not recorded")
        Group {
            if stamp.full != nil {
                // Known clocks already have eight monospaced characters.
                clock
            } else {
                Text(verbatim: "00:00:00").hidden().overlay(alignment: .trailing) { clock }
            }
        }
        .font(.system(size: max(10, fontSize - 3)).monospacedDigit())
        .fixedSize()
        .layoutPriority(2)
    }
}

// MARK: - Prompt

private struct FeedUserBlockView: View {
    let presentation: UserMessagePresentation
    let prompt: FeedMarkdown.Prompt
    let raw: String
    let expanded: Bool
    let contextExpanded: Bool
    let togglePrompt: () -> Void
    let toggleContext: () -> Void
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let router: AgentFeedActionRouter
    @Environment(\.agentPromptBand) private var band
    @State private var openError: String?

    private var chipFontSize: CGFloat { max(10, fontSize - 2) }

    var body: some View {
        let match = prompt.foldedPortionMatches(highlightQuery)
        let folded = !expanded && !match && prompt.preview != nil
        VStack(alignment: .leading, spacing: 5) {
            AgentFeedMarkdownView(
                text: presentation.cleanedText, parsed: folded ? prompt.preview ?? prompt.full : prompt.full,
                mode: folded ? .preview : .prompt, rawPrompt: raw, limitLines: folded && prompt.limitLines,
                fontSize: fontSize, theme: theme, highlightQuery: highlightQuery, remote: router.isRemote,
                onOpenLink: { [router] url in router.openMarkdownLink(url) }
            )
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 34)
            .padding(.trailing, 18)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(Color(nsColor: NSColor(themeHex: band ?? theme.surface)))
            .contextMenu { Button("Copy prompt") { router.copyText(raw) } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Prompt")

            if prompt.preview != nil && !match {
                let count = prompt.remaining
                let more = count == 0 ? "" : " · \(count) more paragraph" + (count == 1 ? "" : "s")
                control(folded ? "Show full prompt" + more : "Show less", action: togglePrompt)
            }
            if let context = presentation.applicationContext {
                let found = !highlightQuery.isEmpty && context.localizedCaseInsensitiveContains(highlightQuery)
                if !found {
                    control("ymux also sent application context · " + (contextExpanded ? "Hide" : "Show"), action: toggleContext)
                }
                if contextExpanded || found {
                    FeedHighlightText.text(context, query: highlightQuery, highlightColor: theme.attentionColor.opacity(0.38))
                        .font(.system(size: fontSize)).foregroundStyle(theme.secondaryTextColor)
                        .lineSpacing(max(2, fontSize * 0.3))
                        .textSelection(.enabled)
                        .frame(maxWidth: fontSize * 50, alignment: .leading)
                        .padding(.leading, 34).padding(.trailing, 18)
                }
            }
            if !presentation.attachments.isEmpty {
                FeedFlowLayout(spacing: 8) {
                    ForEach(presentation.attachments) { attachment in attachmentItem(attachment) }
                }.padding(.leading, 34).padding(.trailing, 18)
            }
            if let openError {
                Text(openError).font(.system(size: chipFontSize)).foregroundStyle(theme.attentionColor)
                    .padding(.leading, 34)
            }
        }
    }

    private func control(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(verbatim: title).font(.system(size: 12)).foregroundStyle(theme.linkColor) }
            .buttonStyle(.plain)
            .padding(.leading, 34)
    }

    @ViewBuilder
    private func attachmentItem(_ attachment: FeedAttachment) -> some View {
        if attachment.isImage, let url = attachment.localURL,
           let thumb = FeedThumbnailCache.shared.thumbnail(for: url) {
            Button {
                openError = router.openControlledAttachment(url)
            } label: {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(height: 54)
                    .frame(minWidth: 54, maxWidth: 140)
                    .clipped()
                    .background(theme.backgroundColor)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .contextMenu { FinderReveal.button(FinderReveal.path(url.path, remote: router.isRemote)) }
            .help(attachment.displayName)
            .accessibilityLabel("Image attachment \(attachment.displayName)")
        } else if let url = attachment.localURL {
            Button {
                openError = router.openControlledAttachment(url)
            } label: {
                attachmentChipLabel(attachment)
            }
            .buttonStyle(.plain)
            .contextMenu { FinderReveal.button(FinderReveal.path(url.path, remote: router.isRemote)) }
            .help(attachment.displayName)
            .accessibilityLabel("Attachment \(attachment.displayName)")
        } else {
            attachmentChipLabel(attachment)
                .help(router.isRemote ? "\(attachment.displayName) (on remote host)" : attachment.displayName)
                .accessibilityLabel("Attachment \(attachment.displayName)")
        }
    }

    private func attachmentChipLabel(_ attachment: FeedAttachment) -> some View {
        HStack(spacing: 6) {
            Image(systemName: attachment.isImage ? "photo" : "doc")
                .font(.system(size: max(9, chipFontSize - 1)))
                .foregroundStyle(theme.mutedTextColor)
            Text(attachment.displayName)
                .font(.system(size: chipFontSize))
                .foregroundStyle(theme.secondaryTextColor)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 9)
        .background(theme.backgroundColor, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor, lineWidth: 1))
    }
}

// MARK: - Work Row (Tool / Thought) & Detail Drawer

/// A new request for every jump, including Forward to the same tool. Rebuilding
/// the row (e.g. after folding the group) must not scroll it a second time.
@MainActor final class FeedToolJump: Equatable {
    let id: String
    var didScroll = false
    init(_ id: String) { self.id = id }
    nonisolated static func == (lhs: FeedToolJump, rhs: FeedToolJump) -> Bool { lhs === rhs }
}

private struct FeedToolDestination: View {
    let jump: FeedToolJump
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        RoundedRectangle(cornerRadius: 5).fill(theme.linkColor.opacity(0.15))
            .overlay(alignment: .leading) { Capsule().fill(theme.linkColor).frame(width: 3).offset(x: -3) }
            .background(ScrollMarker(jump: jump))
            .allowsHitTesting(false)
    }
}

private struct ScrollMarker: NSViewRepresentable {
    let jump: FeedToolJump

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        guard !jump.didScroll else { return }
        DispatchQueue.main.async { [weak view, weak jump] in
            guard let jump, !jump.didScroll, let view, let scroll = view.enclosingScrollView else { return }
            scroll.layoutSubtreeIfNeeded()
            jump.didScroll = true
            let pad = max(0, (scroll.contentSize.height - view.bounds.height) / 2)
            view.scrollToVisible(view.bounds.insetBy(dx: 0, dy: -pad))
        }
    }
}

extension ToolOutputPresentation.Preview {
    func hiddenMatch(in output: String, query: String) -> Bool {
        let hidden = tail ? output.dropLast(text.count) : output.dropFirst(text.count)
        return hidden.range(of: query, options: .caseInsensitive) != nil
    }
}

private struct FeedWorkRowView: View, Equatable {
    let row: FeedWorkRow
    let stamp: FeedStamp
    var split: Int? = nil
    let jump: FeedToolJump?
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let isExpanded: Bool
    let showAllOutputLines: Bool
    let showAllArgLines: Bool
    let isWaitingForApproval: Bool
    let reduceMotion: Bool
    let router: AgentFeedActionRouter
    let onToggleRow: () -> Void
    let onToggleAllLines: () -> Void
    let onToggleAllArgLines: () -> Void

    // A streaming sibling invalidates the group, but unchanged tools can reuse their
    // detail layouts. Actions dispatch by ID against the renderer's latest snapshot.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.stamp == rhs.stamp && lhs.split == rhs.split
            && lhs.jump === rhs.jump && lhs.fontSize == rhs.fontSize && lhs.theme == rhs.theme
            && lhs.highlightQuery == rhs.highlightQuery && lhs.isExpanded == rhs.isExpanded
            && lhs.showAllOutputLines == rhs.showAllOutputLines && lhs.showAllArgLines == rhs.showAllArgLines
            && lhs.isWaitingForApproval == rhs.isWaitingForApproval && lhs.reduceMotion == rhs.reduceMotion
            && lhs.router === rhs.router
    }

    @State private var actionError: String?
    @State private var copiedKind: ToolOutputPresentation.Action.Kind?
    @State private var copiedArgs = false

    private var workFontSize: CGFloat { max(10, fontSize - 1.5) }
    private var monoFontSize: CGFloat { max(10, fontSize - 2) }
    private var metaFontSize: CGFloat { max(10, fontSize - 2.5) }

    private var codeBackgroundColor: Color {
        theme.code.lowercased() == theme.background.lowercased()
            ? theme.surfaceColor
            : Color(nsColor: NSColor(themeHex: theme.code))
    }

    private var displayVerb: String {
        if row.isThought { return "Thought" }
        if row.isFailed { return "Failed" }
        if row.isInProgress { return isWaitingForApproval ? "Waiting for approval" : "Running" }
        if row.isPending { return isWaitingForApproval ? "Waiting for approval" : "Pending" }
        if row.isCancelled { return "Cancelled" }
        return row.verb
    }

    private var displaySecondary: String {
        if isExpanded { return "" }
        if row.isThought { return row.thoughtPreview }
        if row.isFailed, let err = row.firstErrorLine { return err }
        return row.secondary
    }

    var body: some View {
        let highlightColor = theme.attentionColor.opacity(0.38)
        let showSpinner = !row.isThought && row.isInProgress && !isWaitingForApproval

        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard row.hasDetails else { return }
                onToggleRow()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if showSpinner {
                        FeedActivityIndicator(reduceMotion: reduceMotion, color: theme.secondaryTextColor)
                            .frame(width: 11, alignment: .center)
                    } else {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: max(8, workFontSize - 3.5), weight: .semibold))
                            .foregroundStyle(theme.mutedTextColor)
                            .opacity(row.hasDetails ? 1 : 0.35)
                            .frame(width: 11, alignment: .center)
                    }

                    Text(verbatim: displayVerb)
                        .font(.system(size: workFontSize))
                        .foregroundStyle(row.isFailed ? theme.dangerColor : theme.secondaryTextColor)
                        .lineLimit(1)
                        .layoutPriority(1)

                    if !row.object.isEmpty {
                        FeedHighlightText.text(row.object, query: highlightQuery, highlightColor: highlightColor)
                            .font(row.objectIsMonospace
                                  ? .system(size: max(10, (workFontSize * 0.94).rounded()), design: .monospaced)
                                  : .system(size: workFontSize))
                            .foregroundStyle(theme.textColor.opacity(0.88))
                            .layoutPriority(0.5)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if !displaySecondary.isEmpty {
                        FeedHighlightText.text(displaySecondary, query: highlightQuery, highlightColor: highlightColor)
                            .font(!row.isFailed && (["Read", "Edited", "Wrote"].contains(row.verb) || displaySecondary.hasPrefix("/"))
                                  ? .system(size: monoFontSize, design: .monospaced) : .system(size: workFontSize))
                            .foregroundStyle(row.isThought ? theme.secondaryTextColor : theme.mutedTextColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 0)
                    trailingMetric
                    FeedTimestampColumn(stamp: stamp, fontSize: fontSize, theme: theme)
                }
                .padding(.vertical, 2.5)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help([row.fullTarget ?? row.object, stamp.full]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
            .contextMenu { fileActions }

            if isExpanded && row.hasDetails {
                detailContent
                    .padding(.leading, 18)
                    .padding(.top, 2)
                    .padding(.bottom, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if let jump { FeedToolDestination(jump: jump) }
        }
    }

    @ViewBuilder
    private var fileActions: some View {
        if ["Read", "Edited", "Wrote"].contains(row.verb) {
            FinderReveal.button(FinderReveal.path(row.fullTarget, remote: router.isRemote))
        }
    }

    @ViewBuilder
    private var trailingMetric: some View {
        if let diff = row.diff, (diff.addedCount > 0 || diff.removedCount > 0) {
            HStack(spacing: 4) {
                if diff.isApproximate { Text("≈").foregroundStyle(theme.mutedTextColor) }
                if diff.addedCount > 0 {
                    Text(verbatim: "+\(diff.addedCount)")
                        .foregroundStyle(theme.successColor)
                }
                if diff.removedCount > 0 {
                    Text(verbatim: "−\(diff.removedCount)")
                        .foregroundStyle(theme.dangerColor)
                }
            }
            .font(.system(size: workFontSize).monospacedDigit())
            .fixedSize()
        }
        if let metric = row.item.exceptionMetric(split: split) {
            Text(metric)
                .help(split == nil ? metric : "Split by output size")
                .font(.system(size: workFontSize).monospacedDigit())
                .foregroundStyle(theme.mutedTextColor)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private func foldedPortionMatchesQuery(_ lines: [String], visiblePrefix: Int) -> Bool {
        let q = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, lines.count > visiblePrefix else { return false }
        return lines.dropFirst(visiblePrefix).contains { $0.lowercased().contains(q) }
    }

    @ViewBuilder
    private var detailContent: some View {
        let highlightColor = theme.attentionColor.opacity(0.38)
        if row.isThought {
            FeedHighlightText.text(row.thoughtText, query: highlightQuery, highlightColor: highlightColor)
                .font(.system(size: max(10, fontSize - 1)))
                .lineSpacing(max(2, fontSize * 0.28))
                .foregroundStyle(theme.secondaryTextColor)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if row.item.hasKnownTimestamp {
                Text(verbatim: row.diagnostics(remote: router.isRemote, stamp: stamp))
                    .font(.system(size: metaFontSize).monospacedDigit())
                    .foregroundStyle(theme.secondaryTextColor)
                    .padding(.top, 6)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                let live = row.isInProgress || row.isPending
                if let full = row.fullTarget, !full.isEmpty,
                   row.argumentsLines.isEmpty || (live && row.item.arguments?.contains(full) != true) {
                    FeedHighlightText.text(full, query: highlightQuery, highlightColor: highlightColor)
                        .font(.system(size: monoFontSize, design: .monospaced))
                        .foregroundStyle(theme.mutedTextColor)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contextMenu { fileActions }
                }

                if !row.argumentsLines.isEmpty {
                    let argPreviewCap = 6
                    let argFoldThreshold = 8
                    let autoExpandArgs = foldedPortionMatchesQuery(row.argumentsLines, visiblePrefix: argPreviewCap)
                    let needsArgFold = !live && !showAllArgLines && !autoExpandArgs && row.argumentsLines.count > argFoldThreshold
                    let visibleArgs = needsArgFold
                        ? row.argumentsLines.prefix(argPreviewCap).joined(separator: "\n")
                        : row.item.arguments ?? ""

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Arguments")
                                .font(.system(size: metaFontSize, weight: .medium))
                                .foregroundStyle(theme.mutedTextColor)
                            Spacer(minLength: 4)
                            if let rawArgs = row.item.arguments, !rawArgs.isEmpty {
                                Button {
                                    router.copyText(rawArgs)
                                    copiedArgs = true
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                                        copiedArgs = false
                                    }
                                } label: {
                                    Text(copiedArgs ? "Copied" : "Copy")
                                        .font(.system(size: metaFontSize))
                                        .foregroundStyle(copiedArgs ? theme.successColor : theme.linkColor)
                                }
                                .buttonStyle(.plain)
                                .help("Copy tool arguments")
                                .accessibilityIdentifier("tool-copy-arguments")
                            }
                        }

                        FeedHighlightText.text(visibleArgs, query: highlightQuery, highlightColor: highlightColor)
                            .font(.system(size: monoFontSize, design: .monospaced))
                            .lineSpacing(max(2, monoFontSize * 0.25))
                            .foregroundStyle(theme.textColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(codeBackgroundColor, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor, lineWidth: 1))

                        if needsArgFold {
                            Button {
                                onToggleAllArgLines()
                            } label: {
                                Text("Show \(row.argumentsLines.count - argPreviewCap) more lines")
                                    .font(.system(size: metaFontSize))
                                    .foregroundStyle(theme.linkColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let diff = row.diff, !diff.lines.isEmpty {
                    FeedLineDiffView(
                        diff: diff,
                        fontSize: monoFontSize,
                        theme: theme,
                        highlightQuery: highlightQuery
                    )
                }

                if let preview = row.outputPresentation.preview, let output = row.outputPresentation.trimmedOutput {
                    let folded = preview.hiddenLines > 0 || preview.clipped
                    let revealMatch = folded && !highlightQuery.isEmpty && preview.hiddenMatch(in: output, query: highlightQuery)
                    let showFull = showAllOutputLines || revealMatch
                    let text = showFull ? output : preview.text

                    let outputText = FeedHighlightText.text(text, query: highlightQuery, highlightColor: highlightColor)
                    Group {
                        if preview.tail && !showFull {
                            // Long lines must not wrap the latest progress out of the preview.
                            ScrollView(.horizontal) {
                                outputText.fixedSize()
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        } else {
                            outputText
                        }
                    }
                    .font(.system(size: monoFontSize, design: .monospaced))
                    .lineSpacing(max(2, monoFontSize * 0.25))
                    .foregroundStyle(theme.textColor)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(codeBackgroundColor, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor, lineWidth: 1))

                    if folded && !revealMatch {
                        Button {
                            onToggleAllLines()
                        } label: {
                            Group {
                                if showAllOutputLines {
                                    Text("Show less")
                                } else if preview.clipped {
                                    Text("Show full output")
                                } else if preview.tail {
                                    Text("Show \(preview.hiddenLines) earlier lines")
                                } else {
                                    Text("Show \(preview.hiddenLines) more lines")
                                }
                            }
                            .font(.system(size: metaFontSize))
                            .foregroundStyle(theme.linkColor)
                        }
                        .buttonStyle(.plain)
                    }
                } else if row.diff == nil && !row.isInProgress && !row.isPending {
                    Text("No text output")
                        .font(.system(size: metaFontSize))
                        .foregroundStyle(theme.mutedTextColor)
                }

                let diagnostics = row.diagnostics(remote: router.isRemote, stamp: stamp)
                if !diagnostics.isEmpty {
                    Text(verbatim: diagnostics)
                        .font(.system(size: metaFontSize).monospacedDigit())
                        .foregroundStyle(theme.secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if row.outputPresentation.showsFooter {
                    toolFooter(row.outputPresentation)
                }

                if let actionError {
                    Text(actionError)
                        .font(.system(size: metaFontSize))
                        .foregroundStyle(theme.attentionColor)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func toolFooter(_ presentation: ToolOutputPresentation) -> some View {
        HStack(spacing: 14) {
            if let statusLabel = presentation.statusLabel {
                Text(statusLabel)
                    .font(.system(size: metaFontSize))
                    .foregroundStyle(theme.mutedTextColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.item.outputFile ?? statusLabel)
            }
            Spacer(minLength: 4)
            if let secondary = presentation.secondaryAction {
                footerActionButton(secondary)
            }
            if let primary = presentation.primaryAction {
                footerActionButton(primary)
            }
        }
        .padding(.top, 2)
        .contextMenu { FinderReveal.button(FinderReveal.path(row.item.outputFile, remote: router.isRemote)) }
    }

    private func footerActionButton(_ action: ToolOutputPresentation.Action) -> some View {
        let isCopied = copiedKind == action.kind && action.isCopy
        return Button {
            performAction(action)
        } label: {
            Text(isCopied ? "Copied" : action.label)
                .font(.system(size: metaFontSize))
                .foregroundStyle(isCopied ? theme.successColor : theme.linkColor)
        }
        .buttonStyle(.plain)
        .help(action.help)
        .accessibilityLabel(action.label)
        .accessibilityIdentifier(action.accessibilityID)
    }

    private func performAction(_ action: ToolOutputPresentation.Action) {
        actionError = nil
        switch action.kind {
        case .openLocalFile(let path):
            actionError = router.openLocalFile(path)

        case .openFullOutput:
            // Strictly verify cached full output completeness — never silently masquerade preview as full.
            guard let full = router.verifiedCompleteFullOutput(for: row.item) else {
                actionError = "Full output is no longer cached."
                return
            }
            actionError = router.openTextInEditor(full, title: row.item.title ?? row.item.text, itemID: row.item.id)

        case .openPreviewInEditor:
            guard let preview = row.item.output, !preview.isEmpty else {
                actionError = "Preview output is unavailable."
                return
            }
            actionError = router.openTextInEditor(preview, title: row.item.title ?? row.item.text, itemID: row.item.id)

        case .copyPath(let path):
            router.copyText(path)
            flashCopied(action.kind)

        case .copyOutput:
            if action.copiesFullOutput {
                guard let full = router.verifiedCompleteFullOutput(for: row.item) else {
                    actionError = "Full output is no longer cached."
                    return
                }
                router.copyText(full)
            } else {
                guard let preview = row.item.output, !preview.isEmpty else {
                    actionError = "Preview output is unavailable."
                    return
                }
                router.copyText(preview)
            }
            flashCopied(action.kind)

        case .openRemoteVSCode(let path):
            actionError = router.openRemoteInVSCode(path)
        }
    }

    private func flashCopied(_ kind: ToolOutputPresentation.Action.Kind) {
        copiedKind = kind
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedKind == kind { copiedKind = nil }
        }
    }
}

// MARK: - Real Line-Level Diff View

private struct FeedLineDiffView: View {
    let diff: FeedDiff
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    @State private var containerWidth: CGFloat = 200

    var body: some View {
        let highlightColor = theme.attentionColor.opacity(0.38)
        let addedBg: Color = theme.color(.addedLine)
        let removedBg: Color = theme.color(.removedLine)

        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.lines) { line in
                        let bg: Color = {
                            switch line.kind {
                            case .added: return addedBg
                            case .removed: return removedBg
                            case .context: return .clear
                            }
                        }()
                        let fg: Color = line.kind == .context ? theme.secondaryTextColor : theme.textColor
                        let prefixColor: Color = {
                            switch line.kind {
                            case .added: return theme.successColor
                            case .removed: return theme.dangerColor
                            case .context: return theme.mutedTextColor
                            }
                        }()
                        let prefix = Text(verbatim: line.prefix + " ").foregroundStyle(prefixColor)
                        let content = FeedHighlightText.text(line.text, query: highlightQuery, highlightColor: highlightColor)
                            .foregroundStyle(fg)
                        Text("\(prefix)\(content)")
                            .font(.system(size: fontSize, design: .monospaced))
                            .lineSpacing(max(2, fontSize * 0.25))
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(bg)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: max(200, containerWidth), alignment: .leading)
            }

            if diff.truncatedLineCount > 0 {
                Text("… \(diff.truncatedLineCount) more diff line\(diff.truncatedLineCount == 1 ? "" : "s")\(diff.isApproximate ? " (large change)" : "")")
                    .font(.system(size: max(10, fontSize - 0.5)))
                    .foregroundStyle(theme.mutedTextColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.surfaceColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { containerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in containerWidth = w }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor, lineWidth: 1))
    }
}

// MARK: - Reduce-Motion Aware Activity Indicator

struct FeedActivityIndicator: View {
    let reduceMotion: Bool
    let color: Color
    @Environment(\.workspaceKeyboard) private var keyboard

    static func spins(region: FocusRegion?, reduceMotion: Bool) -> Bool {
        region == .agent && !reduceMotion
    }

    // Only the indicator observes focus. It never invalidates an equatable feed row.
    var body: some View {
        if let keyboard {
            FocusedIndicator(state: keyboard.state, indicator: self)
        } else {
            mark(spinning: false)
        }
    }

    private struct FocusedIndicator: View {
        @ObservedObject var state: FocusRegionState
        let indicator: FeedActivityIndicator
        var body: some View {
            indicator.mark(spinning: FeedActivityIndicator.spins(region: state.region, reduceMotion: indicator.reduceMotion))
        }
    }

    @ViewBuilder private func mark(spinning: Bool) -> some View {
        if !spinning {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .frame(width: 11, height: 11)
        } else {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.8)
                .frame(width: 11, height: 11)
        }
    }
}
