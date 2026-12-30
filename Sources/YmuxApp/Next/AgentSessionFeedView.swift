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

/// Native timeline panel for agents without a terminal: Antigravity's, and Claude Code, Codex and Pi set to it.
/// Reuses its view hierarchy across session switches (no `.id(s.id)`), subscribes only to
/// the active session's `SessionFeedChannel`, and renders assistant prose with TextKit 1.
struct AgentSessionFeedView: View {
    @LiveModel var model: any WorkspaceHost
    let session: Session

    @Environment(\.workspaceWindow) private var workspace
    @StateObject private var fallbackStore = AgentFeedSessionStore()
    @StateObject private var router = AgentFeedActionRouter()
    @StateObject private var scrollController = AgentFeedScrollController()
    @State private var activeKey: String?
    @State private var visibilityToken = UUID()

    init(model: any WorkspaceHost, session: Session) {
        _model = LiveModel(wrappedValue: model)
        self.session = session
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
            activeKey = nil
            VisibleFeedSessions.shared.hide(token: visibilityToken)
        }
    }
}

// MARK: - Per-Session Subscribed Content Shell

private struct AgentSessionFeedContent: View {
    @LiveModel var model: any WorkspaceHost
    let session: Session
    let sessionKey: String
    @ObservedObject var channel: SessionFeedChannel
    @ObservedObject var store: AgentFeedSessionStore
    let router: AgentFeedActionRouter
    @ObservedObject var scrollController: AgentFeedScrollController

    @Environment(\.workspaceTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var renderer = AgentFeedRenderer()
    @State private var loadingSessionKey: String?
    @State private var approvalMaxHeight: CGFloat = 272
    @State private var composerFocused: Bool = false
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
            maxBlocks: uiState.windowState.maxBlocks
        ))
    }

    private func render(_ request: Request) {
        router.configure(model: model, session: session)
        let builder = store.builder(for: request.session)
        let items = feedState.items
        let directories = router.attachmentDirectories(for: session)
        // Only truncated local inline output can offer "Open full output".
        // Get the immutable strings here, and validate their lengths off-main.
        let outputs = router.fullOutputCandidates(for: items)
        renderer.request(for: request.session) {
            try await builder.build(key: request.key, items: items, directories: directories, fullOutputs: outputs)
        }
    }

    var body: some View {
        let snapshot = renderer.snapshot(for: sessionKey)
        VStack(spacing: 0) {
            if uiState.showFind {
                findBar(matchCount: snapshot?.result.totalRawMatchCount ?? 0)
                Divider()
            }
            if let snapshot {
                timelineArea(snapshot)
            } else {
                theme.backgroundColor.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            bottomDock
        }
        .onChange(of: request, initial: true) { _, request in render(request) }
        .onDisappear { renderer.cancel() }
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
        .background {
            Button("") {
                toggleFind()
            }
            .keyboardShortcut("f", modifiers: .command)
            .hidden()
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
        let nextShow = !uiState.showFind
        store.update(sessionKey) { s in
            s.showFind = nextShow
            if !nextShow { s.findQuery = "" }
        }
        if nextShow {
            DispatchQueue.main.async { findFocused = true }
        }
    }

    private func closeFind() {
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

        let expandedIDs = uiState.expandedIDs
        let isWaitingApproval = !pendingRequests.isEmpty
        let referenceDay = Calendar.current.startOfDay(for: Date())

        return ZStack(alignment: .bottom) {
            ScrollView {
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
                        VStack(alignment: .leading, spacing: 28) {
                            ForEach(windowed.turns) { turn in
                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(turn.blocks) { block in
                                        FeedBlockView(
                                            block: block,
                                            markdown: snapshot.markdown,
                                            fontSize: fontSize,
                                            theme: theme,
                                            referenceDay: referenceDay,
                                            highlightQuery: snapshot.key.filterQuery,
                                            expandedIDs: expandedIDs,
                                            autoExpandedGroupIDs: built.autoExpandedGroupIDs,
                                            autoExpandedRowIDs: built.autoExpandedRowIDs,
                                            isWaitingForApproval: isWaitingApproval && turn.isActiveTurn,
                                            reduceMotion: isReduceMotion,
                                            router: router,
                                            onToggle: { toggleID in
                                                store.toggleExpanded(toggleID, for: sessionKey)
                                            }
                                        )
                                        .equatable()
                                    }
                                }
                            }
                        }
                    }

                    if session.activeTurn != nil && !built.hasInProgressToolInActiveTurn {
                        HStack(spacing: 8) {
                            FeedActivityIndicator(reduceMotion: isReduceMotion, color: theme.secondaryTextColor)
                            Text(feedState.activeStatus ?? "Working…")
                                .font(.system(size: workFontSize))
                                .foregroundStyle(theme.secondaryTextColor)
                        }
                        .padding(.top, 12)
                        .id("feed-working-tail")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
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
        VStack(alignment: .leading, spacing: 6) {
            if isFiltering {
                Text("No timeline items match “\(activeFilterQuery)”.")
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            } else if let problem = model.view.claudeStartProblems[session.id] {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.attentionColor)
                    .textSelection(.enabled)
            } else if !latest.isEmpty {
                Text(latest)
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.textColor)
                    .textSelection(.enabled)
            } else if isLoading || session.activeTurn != nil {
                HStack(spacing: 8) {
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
        .padding(.vertical, 12)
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
            composerBox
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
        let draftBinding = Binding<String>(
            get: { uiState.draft },
            set: { newValue in store.update(sessionKey) { $0.draft = newValue } }
        )
        let placeholder = session.activeTurn != nil ? "Steer the current turn…" : "Message \(session.provider.title)…"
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

                HStack(spacing: 12) {
                    if session.readOnly || session.provider == .agy {
                        Text(session.readOnly ? "Read-only" : "Auto")
                            .font(.system(size: metaFontSize))
                            .foregroundStyle(session.readOnly ? theme.attentionColor : theme.mutedTextColor)
                    }

                    if let tokens = session.contextTokens, tokens > 0 {
                        Text(ContextUsage.label(tokens) + " tokens")
                            .font(.system(size: metaFontSize))
                            .foregroundStyle(theme.mutedTextColor)
                    }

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

                    Spacer(minLength: 4)

                    if let sendKeys = Shortcuts.keys(.send) {
                        Text(sendKeys)
                            .font(.system(size: metaFontSize))
                            .foregroundStyle(theme.mutedTextColor)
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
            .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(composerFocused ? theme.linkColor : theme.borderColor, lineWidth: 1)
            )
            .padding(.top, uiState.composerError == nil ? 10 : 2)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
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
                                .frame(width: 12, alignment: .center)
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

private struct FeedBlockView: View, Equatable {
    let block: FeedBlock
    let markdown: [String: [FeedMarkdown.Segment]]
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let referenceDay: Date
    let highlightQuery: String
    let expandedIDs: Set<String>
    let autoExpandedGroupIDs: Set<String>
    let autoExpandedRowIDs: Set<String>
    let isWaitingForApproval: Bool
    let reduceMotion: Bool
    let router: AgentFeedActionRouter
    let onToggle: (String) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.block == rhs.block,
              lhs.fontSize == rhs.fontSize,
              lhs.theme == rhs.theme,
              lhs.referenceDay == rhs.referenceDay,
              lhs.highlightQuery == rhs.highlightQuery,
              lhs.isWaitingForApproval == rhs.isWaitingForApproval,
              lhs.reduceMotion == rhs.reduceMotion else {
            return false
        }
        // Only compare expansion keys relevant to this block!
        switch lhs.block {
        case .user, .assistant, .background, .compaction, .status:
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
        case .user(_, let item, let presentation):
            FeedUserBlockView(
                presentation: presentation,
                timestamp: item.hasKnownTimestamp ? item.timestamp : nil,
                referenceDay: referenceDay,
                fontSize: fontSize,
                theme: theme,
                highlightQuery: highlightQuery,
                router: router
            )

        case .assistant(_, let text, let timestamp):
            VStack(alignment: .leading, spacing: 3) {
                AgentFeedMarkdownView(
                    text: text,
                    parsed: markdown[text],
                    fontSize: fontSize,
                    theme: theme,
                    highlightQuery: highlightQuery,
                    remote: router.isRemote,
                    onOpenLink: { [router] url in router.openMarkdownLink(url) }
                )
                .equatable()

                if let timestamp {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        FeedTimestampLabel(
                            date: timestamp,
                            referenceDay: referenceDay,
                            fontSize: metaFontSize,
                            color: theme.mutedTextColor
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .singleWork(let row):
            FeedWorkRowView(
                row: row,
                fontSize: fontSize,
                theme: theme,
                referenceDay: referenceDay,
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
            workGroupView(group)

        case .background(_, let title, let subtitle, let status, let timestamp):
            HStack(spacing: 8) {
                if status == .completed {
                    Text("✓")
                        .font(.system(size: workFontSize))
                        .foregroundStyle(theme.secondaryTextColor)
                        .frame(width: 12, alignment: .center)
                } else if status == .failed {
                    Text("✕")
                        .font(.system(size: workFontSize, weight: .semibold))
                        .foregroundStyle(theme.dangerColor)
                        .frame(width: 12, alignment: .center)
                } else {
                    FeedActivityIndicator(reduceMotion: reduceMotion, color: theme.secondaryTextColor)
                }
                Text("Background task")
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
                if let timestamp {
                    FeedTimestampLabel(
                        date: timestamp,
                        referenceDay: referenceDay,
                        fontSize: metaFontSize,
                        color: theme.mutedTextColor
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .compaction(_, let label, let timestamp):
            let displayLabel: String = {
                guard let timestamp else { return label }
                return "\(label) · \(FeedFormatting.formatTimestamp(timestamp, relativeTo: referenceDay))"
            }()
            HStack(spacing: 10) {
                Rectangle().fill(theme.borderColor).frame(height: 1)
                Text(displayLabel)
                    .font(.system(size: metaFontSize).monospacedDigit())
                    .foregroundStyle(theme.mutedTextColor)
                    .fixedSize()
                    .help(timestamp.map { FeedFormatting.formatFullTimestamp($0) } ?? label)
                Rectangle().fill(theme.borderColor).frame(height: 1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)

        case .status(_, let text, let isError, let timestamp):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: isError ? "exclamationmark.triangle" : "info.circle")
                    .font(.system(size: max(10, fontSize - 1)))
                    .foregroundStyle(isError ? theme.dangerColor : theme.secondaryTextColor)
                FeedHighlightText.text(text, query: highlightQuery, highlightColor: theme.attentionColor.opacity(0.38))
                    .font(.system(size: max(10, fontSize - 1)))
                    .foregroundStyle(isError ? theme.dangerColor : theme.secondaryTextColor)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                if let timestamp {
                    FeedTimestampLabel(
                        date: timestamp,
                        referenceDay: referenceDay,
                        fontSize: metaFontSize,
                        color: theme.mutedTextColor
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func workGroupView(_ group: FeedWorkGroup) -> some View {
        let isGroupOpen = expandedIDs.contains(group.id) || autoExpandedGroupIDs.contains(group.id)
        let summaryText = isGroupOpen ? group.expandedSummary : group.collapsedSummary
        let showHeader = !summaryText.isEmpty || group.failureCount > 0

        VStack(alignment: .leading, spacing: 2) {
            if showHeader {
                Button {
                    onToggle(group.id)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isGroupOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: max(8, workFontSize - 3.5), weight: .semibold))
                            .foregroundStyle(theme.mutedTextColor)
                            .frame(width: 10, alignment: .center)
                        if !summaryText.isEmpty {
                            Text(summaryText)
                                .font(.system(size: workFontSize))
                                .foregroundStyle(theme.secondaryTextColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if group.failureCount > 0 {
                            if !summaryText.isEmpty {
                                Text("·")
                                    .font(.system(size: workFontSize))
                                    .foregroundStyle(theme.mutedTextColor)
                            }
                            Text(verbatim: "\(group.failureCount) failed")
                                .font(.system(size: workFontSize))
                                .foregroundStyle(theme.dangerColor)
                                .fixedSize()
                        }
                        Spacer(minLength: 8)
                        if let start = group.timestamp {
                            FeedTimestampLabel(
                                date: start,
                                endDate: group.lastTimestamp,
                                referenceDay: referenceDay,
                                fontSize: metaFontSize,
                                color: theme.mutedTextColor
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feed-group-\(group.id)")
            }

            if isGroupOpen {
                HStack(alignment: .top, spacing: 0) {
                    Rectangle()
                        .fill(theme.borderColor)
                        .frame(width: 1)
                        .padding(.leading, 5)
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(group.rows) { row in
                            FeedWorkRowView(
                                row: row,
                                fontSize: fontSize,
                                theme: theme,
                                referenceDay: referenceDay,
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
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)
            } else {
                let surfaced = group.surfacedCollapsedRows
                if !surfaced.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(surfaced) { row in
                            FeedWorkRowView(
                                row: row,
                                fontSize: fontSize,
                                theme: theme,
                                referenceDay: referenceDay,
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
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Subtle Timestamp Label

private struct FeedTimestampLabel: View {
    let date: Date
    var endDate: Date? = nil
    let referenceDay: Date
    let fontSize: CGFloat
    let color: Color

    var body: some View {
        let label = FeedFormatting.formatTimestamp(date, relativeTo: referenceDay)
        let tooltip: String = {
            if let endDate {
                return FeedFormatting.formatTimestampRange(start: date, end: endDate)
            }
            return FeedFormatting.formatFullTimestamp(date)
        }()
        Text(label)
            .font(.system(size: fontSize).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .help(tooltip)
    }
}

// MARK: - User Message Block (Option 2: surface pill, no "You" header, cleaned attachments)

private struct FeedUserBlockView: View {
    let presentation: UserMessagePresentation
    let timestamp: Date?
    let referenceDay: Date
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let highlightQuery: String
    let router: AgentFeedActionRouter
    @State private var openError: String?

    private var chipFontSize: CGFloat { max(10, fontSize - 2) }
    private var metaFontSize: CGFloat { max(10, fontSize - 2.5) }

    private var canPlaceTimestampInline: Bool {
        timestamp != nil
            && presentation.attachments.isEmpty
            && !presentation.cleanedText.isEmpty
            && !presentation.cleanedText.contains("\n")
            && presentation.cleanedText.count <= 60
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if canPlaceTimestampInline, let timestamp {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    FeedHighlightText.text(
                        presentation.cleanedText,
                        query: highlightQuery,
                        highlightColor: theme.attentionColor.opacity(0.38)
                    )
                    .font(.system(size: fontSize))
                    .lineSpacing(max(2, fontSize * 0.3))
                    .foregroundStyle(theme.textColor)
                    .textSelection(.enabled)
                    Spacer(minLength: 8)
                    FeedTimestampLabel(
                        date: timestamp,
                        referenceDay: referenceDay,
                        fontSize: metaFontSize,
                        color: theme.mutedTextColor
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                if !presentation.cleanedText.isEmpty {
                    FeedHighlightText.text(
                        presentation.cleanedText,
                        query: highlightQuery,
                        highlightColor: theme.attentionColor.opacity(0.38)
                    )
                    .font(.system(size: fontSize))
                    .lineSpacing(max(2, fontSize * 0.3))
                    .foregroundStyle(theme.textColor)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !presentation.attachments.isEmpty {
                    FeedFlowLayout(spacing: 8) {
                        ForEach(presentation.attachments) { attachment in
                            attachmentItem(attachment)
                        }
                    }
                }

                if let timestamp {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        FeedTimestampLabel(
                            date: timestamp,
                            referenceDay: referenceDay,
                            fontSize: metaFontSize,
                            color: theme.mutedTextColor
                        )
                    }
                    .padding(.top, -2)
                }
            }

            if let openError {
                Text(openError)
                    .font(.system(size: chipFontSize))
                    .foregroundStyle(theme.attentionColor)
            }
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("You")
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

private struct FeedWorkRowView: View {
    let row: FeedWorkRow
    let fontSize: CGFloat
    let theme: WorkspaceTheme
    let referenceDay: Date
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
                        .fixedSize()

                    if !row.object.isEmpty {
                        FeedHighlightText.text(row.object, query: highlightQuery, highlightColor: highlightColor)
                            .font(row.objectIsMonospace
                                  ? .system(size: max(10, (workFontSize * 0.94).rounded()), design: .monospaced)
                                  : .system(size: workFontSize))
                            .foregroundStyle(theme.textColor.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if !displaySecondary.isEmpty {
                        FeedHighlightText.text(displaySecondary, query: highlightQuery, highlightColor: highlightColor)
                            .font(.system(size: workFontSize))
                            .foregroundStyle(row.isThought ? theme.secondaryTextColor : theme.mutedTextColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        trailingMetric
                        if let ts = row.timestamp {
                            FeedTimestampLabel(
                                date: ts,
                                referenceDay: referenceDay,
                                fontSize: metaFontSize,
                                color: theme.mutedTextColor
                            )
                        }
                    }
                }
                .padding(.vertical, 2.5)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(row.fullTarget ?? row.object)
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
        } else if let badge = row.outputPresentation.collapsedBadge {
            Text(badge)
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
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if row.argumentsLines.isEmpty, let full = row.fullTarget, !full.isEmpty {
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
                    let needsArgFold = !showAllArgLines && !autoExpandArgs && row.argumentsLines.count > argFoldThreshold
                    let visibleArgs = needsArgFold
                        ? row.argumentsLines.prefix(argPreviewCap).joined(separator: "\n")
                        : row.argumentsLines.joined(separator: "\n")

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

                        Text(FeedHighlightText.attributed(visibleArgs, query: highlightQuery, highlightColor: highlightColor))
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

                if !row.outputLines.isEmpty {
                    let autoExpandOutput = foldedPortionMatchesQuery(row.outputLines, visiblePrefix: 10)
                    let needsFold = !showAllOutputLines && !autoExpandOutput && row.outputLines.count > 12
                    let visibleText = needsFold
                        ? row.outputLines.prefix(10).joined(separator: "\n")
                        : row.outputLines.joined(separator: "\n")

                    FeedHighlightText.text(visibleText, query: highlightQuery, highlightColor: highlightColor)
                        .font(.system(size: monoFontSize, design: .monospaced))
                        .lineSpacing(max(2, monoFontSize * 0.25))
                        .foregroundStyle(theme.textColor)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .background(codeBackgroundColor, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor, lineWidth: 1))

                    if needsFold {
                        Button {
                            onToggleAllLines()
                        } label: {
                            Text("Show \(row.outputLines.count - 10) more lines")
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
                        HStack(spacing: 0) {
                            Text(verbatim: line.prefix + " ")
                                .foregroundStyle(prefixColor)
                            FeedHighlightText.text(line.text, query: highlightQuery, highlightColor: highlightColor)
                                .foregroundStyle(fg)
                            Spacer(minLength: 0)
                        }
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

private struct FeedActivityIndicator: View {
    let reduceMotion: Bool
    let color: Color

    var body: some View {
        if reduceMotion {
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
