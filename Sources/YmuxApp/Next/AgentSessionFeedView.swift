import SwiftUI
import AppKit
import YmuxCore
import YmuxProtocol

/// Tracks which native feed sessions are currently shown in open windows so idle
/// hibernation treats a visible `AgentSessionFeedView` the same as a visible terminal.
@MainActor final class VisibleFeedSessions {
    static let shared = VisibleFeedSessions()
    private var shown: [UUID: String] = [:]
    var sessionIDs: Set<String> { Set(shown.values) }
    func show(_ sessionID: String, token: UUID) { shown[token] = sessionID }
    func hide(token: UUID) { shown.removeValue(forKey: token) }
}

/// Compact, developer-oriented native timeline panel for protocol-driven agents (Antigravity ACP).
/// Approvals for goal / manager / quick-chat agents are handled natively in the left pane;
/// this panel shows only a 1-line status strip unless the session is standalone.
struct AgentSessionFeedView: View {
    @LiveModel var model: any WorkspaceHost
    let session: Session
    @ObservedObject private var liveOutput: LiveOutput
    @Environment(\.workspaceTheme) private var theme

    @State private var draft = ""
    @State private var sending = false
    @State private var composerError: String?
    @State private var showFind = false
    @State private var findQuery = ""
    @State private var stepsExpandedOverride: Bool?
    @StateObject private var scrollController = AgentFeedScrollController()
    @State private var loadingFeed = false
    @State private var visibilityToken = UUID()

    init(model: any WorkspaceHost, session: Session) {
        _model = LiveModel(wrappedValue: model)
        self.session = session
        _liveOutput = ObservedObject(wrappedValue: model.liveOutput)
    }

    private var fontSize: CGFloat { CGFloat(model.view.state.settings.terminalTextSize) }
    private var rowFontSize: CGFloat { max(11, fontSize - 1) }
    private var detailFontSize: CGFloat { max(10, fontSize - 2) }

    private var feedState: AgentFeedState { liveOutput.feedState(for: session.id) }
    private var stepsAllTerminal: Bool {
        !feedState.steps.isEmpty && feedState.steps.allSatisfy { $0.status == .done || $0.status == .skipped }
    }
    private var stepsExpandedBinding: Binding<Bool> {
        let defaultExpanded = session.activeTurn != nil || !stepsAllTerminal
        return Binding(
            get: { stepsExpandedOverride ?? defaultExpanded },
            set: { stepsExpandedOverride = $0 }
        )
    }
    private var pendingApprovals: [Attention] {
        model.view.attention.filter { $0.sessionID == session.id && $0.method == "agy/requestPermission" }
    }
    private var hasLeftPaneApprovalSurface: Bool {
        !session.isStandalone || session.isQuickChat || session.isSideChat
    }
    private var filteredItems: [AgentFeedItem] {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard showFind && !q.isEmpty else { return feedState.items }
        return feedState.items.filter { item in
            item.text.lowercased().contains(q)
                || (item.title?.lowercased().contains(q) ?? false)
                || (item.subtitle?.lowercased().contains(q) ?? false)
                || (item.output?.lowercased().contains(q) ?? false)
                || (item.outputFile?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            approvalBanner
            if showFind { findBar; Divider() }
            timelineArea
            if !feedState.steps.isEmpty {
                Divider()
                AgentStepsProgressBar(
                    steps: feedState.steps,
                    activeStatus: feedState.activeStatus,
                    isWorking: session.activeTurn != nil,
                    fontSize: fontSize,
                    expanded: stepsExpandedBinding
                )
            }
            Divider()
            composerArea
        }
        .background(theme.backgroundColor)
        .environment(\.agentFeedToolActions, toolActions)
        .task(id: session.id) {
            stepsExpandedOverride = nil
            scrollController.resetForNewSession()
            loadingFeed = true
            defer { loadingFeed = false }
            await model.loadSessionFeed(session.id)
        }
        .onAppear {
            if model is Coordinator { VisibleFeedSessions.shared.show(session.id, token: visibilityToken) }
        }
        .onChange(of: session.id) { _, newID in
            if model is Coordinator { VisibleFeedSessions.shared.show(newID, token: visibilityToken) }
        }
        .onDisappear {
            VisibleFeedSessions.shared.hide(token: visibilityToken)
        }
        .onChange(of: stepsAllTerminal) { _, _ in
            stepsExpandedOverride = nil
        }
        .onChange(of: session.activeTurn != nil) { wasWorking, isWorking in
            if wasWorking && !isWorking && stepsAllTerminal {
                stepsExpandedOverride = nil
            }
        }
        .background {
            Button("") {
                withAnimation(.easeInOut(duration: 0.12)) {
                    showFind.toggle()
                    if !showFind { findQuery = "" }
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            .hidden()
        }
    }

    // MARK: - Approval Banner (1-line strip for left-pane sessions; full card only for standalone)

    @ViewBuilder
    private var approvalBanner: some View {
        if !pendingApprovals.isEmpty {
            if hasLeftPaneApprovalSurface {
                let targetLabel = (session.isGoalManager || session.isQuickChat) ? "discussion" : "Needs you"
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: rowFontSize, weight: .semibold))
                        .foregroundStyle(theme.attentionColor)
                    Text("Waiting for approval in \(targetLabel)")
                        .font(.system(size: rowFontSize, weight: .medium))
                        .foregroundStyle(theme.textColor)
                    if pendingApprovals.count > 1 {
                        Text("(\(pendingApprovals.count))")
                            .font(.system(size: rowFontSize))
                            .foregroundStyle(theme.secondaryTextColor)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(theme.attentionColor.opacity(0.12))
                .accessibilityIdentifier("feed-approval-strip")
                Divider()
            } else {
                VStack(spacing: 8) {
                    ForEach(pendingApprovals) { req in
                        ApprovalCardView(model: model, request: req, showViewAgent: false)
                    }
                }
                .padding(10)
                .background(theme.attentionColor.opacity(0.06))
                Divider()
            }
        }
    }

    // MARK: - Find Bar

    private var findBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: rowFontSize))
                .foregroundStyle(theme.secondaryTextColor)
            TextField("Filter timeline…", text: $findQuery)
                .textFieldStyle(.plain)
                .font(.system(size: rowFontSize))
            if !findQuery.isEmpty {
                Text("\(filteredItems.count) match\(filteredItems.count == 1 ? "" : "es")")
                    .font(.system(size: detailFontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            }
            Button {
                showFind = false
                findQuery = ""
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: rowFontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close filter")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(theme.surfaceColor)
    }

    // MARK: - Timeline

    private var timelineArea: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if filteredItems.isEmpty {
                        emptyPlaceholder
                    } else {
                        ForEach(filteredItems) { item in
                            AgentFeedRow(item: item, fontSize: fontSize)
                                .id(item.id)
                        }
                    }
                    if session.activeTurn != nil, feedState.steps.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(feedState.activeStatus ?? "Working…")
                                .font(.system(size: rowFontSize))
                                .foregroundStyle(theme.secondaryTextColor)
                        }
                        .padding(.top, 4)
                        .id("feed-working-tail")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(AgentFeedScrollAttachView(controller: scrollController))
            }
            .onChange(of: feedState.revision) { _, _ in
                scrollController.noteContentMayChange()
            }
            .onChange(of: session.activeTurn != nil) { _, _ in
                scrollController.noteContentMayChange()
            }
            .onChange(of: feedState.steps.isEmpty) { _, _ in
                scrollController.noteContentMayChange()
            }
            .onChange(of: fontSize) { _, _ in
                scrollController.noteContentMayChange()
            }
            .onChange(of: showFind) { _, _ in
                scrollController.noteContentMayChange()
            }
            .onChange(of: findQuery) { _, _ in
                scrollController.noteContentMayChange()
            }
            .onAppear {
                scrollController.noteContentMayChange()
            }

            if !scrollController.isPinnedToBottom {
                Button {
                    scrollController.scrollToBottom(animated: true)
                } label: {
                    Label("Latest", systemImage: "arrow.down")
                        .font(.system(size: detailFontSize, weight: .semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.borderColor))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("feed-latest-button")
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var emptyPlaceholder: some View {
        let latest = session.latestOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 6) {
            if showFind && !findQuery.isEmpty {
                Text("No timeline items match “\(findQuery)”.")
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
            } else if loadingFeed || session.activeTurn != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.activeTurn != nil ? "Connecting to Antigravity…" : "Loading session…")
                        .font(.system(size: fontSize))
                        .foregroundStyle(theme.secondaryTextColor)
                }
            } else {
                Text("Send a message below to start or continue this Antigravity session.")
                    .font(.system(size: fontSize))
                    .foregroundStyle(theme.secondaryTextColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    // MARK: - Bottom Composer

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let composerError {
                Text(composerError)
                    .font(.system(size: rowFontSize))
                    .foregroundStyle(theme.dangerColor)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    session.activeTurn != nil ? "Steer current turn…" : "Message Antigravity…",
                    text: $draft,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: fontSize))
                .lineLimit(1...6)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.borderColor))
                .onSubmit { submitComposer() }
                .disabled(sending || session.archived || session.isHistoryOnly)
                .accessibilityIdentifier("agent-feed-composer")

                if session.activeTurn != nil {
                    Button {
                        Task {
                            do { try await model.interrupt(session.id) }
                            catch { composerError = error.localizedDescription }
                        }
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: max(18, fontSize + 5)))
                            .foregroundStyle(theme.dangerColor)
                    }
                    .buttonStyle(.plain)
                    .help("Stop current turn")
                    .accessibilityLabel("Stop")
                }

                Button {
                    submitComposer()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: max(18, fontSize + 5)))
                        .foregroundStyle(canSend ? Color.accentColor : theme.secondaryTextColor.opacity(0.4))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help(session.activeTurn != nil ? "Steer turn" : "Send message")
                .accessibilityLabel(session.activeTurn != nil ? "Steer" : "Send")
            }

            // Compact footer metadata strip: mode pill + context tokens + filter toggle
            HStack(spacing: 8) {
                Text(session.readOnly ? "Read-only" : "Auto")
                    .font(.system(size: detailFontSize, weight: .medium))
                    .foregroundStyle(session.readOnly ? theme.attentionColor : theme.secondaryTextColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(theme.surfaceColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.borderColor))

                if let tokens = session.contextTokens, tokens > 0 {
                    Text(ContextUsage.label(tokens) + " tokens")
                        .font(.system(size: detailFontSize))
                        .foregroundStyle(theme.secondaryTextColor)
                }

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        showFind.toggle()
                        if !showFind { findQuery = "" }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: rowFontSize))
                        .foregroundStyle(showFind ? Color.accentColor : theme.secondaryTextColor)
                }
                .buttonStyle(.plain)
                .help("Filter timeline (⌘F)")
                .accessibilityLabel("Filter timeline")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var canSend: Bool {
        !sending && !session.archived && !session.isHistoryOnly
            && model.view.canStartWork(provider: session.provider)
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitComposer() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canSend else { return }
        draft = ""
        sending = true
        composerError = nil
        scrollController.scrollToBottom(animated: false)
        Task {
            do {
                _ = try await model.promptSession(session.id, text: text, steers: true)
            } catch {
                draft = text
                composerError = error.localizedDescription
            }
            sending = false
        }
    }

    private var toolActions: AgentFeedToolActions {
        let isRemote = model.view.isRemote
        let remoteHost = model as? RemoteHost
        let canVSCode = remoteHost.map { VSCodeRemoteLocation(host: $0.config) != nil } ?? false
        let sessionID = session.id
        return AgentFeedToolActions(
            isRemote: isRemote,
            canOpenRemoteInVSCode: canVSCode,
            openLocalFile: { path in
                guard !isRemote else { return nil }
                guard LocalLinks.open(URL(fileURLWithPath: path)) else {
                    return "File no longer exists or could not be opened."
                }
                return nil
            },
            openTextInEditor: { text, title, itemID in
                do {
                    let url = try AgyToolOutputFiles.writeTemporaryOutput(text, title: title, itemID: itemID)
                    guard LocalLinks.open(url) else {
                        return "No app could open the output file."
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            fullText: { itemID in
                model.fullToolOutput(sessionID: sessionID, itemID: itemID)
            },
            openRemoteInVSCode: { path in
                guard let remoteHost else { return "Remote host is unavailable." }
                return RemoteVSCode.open(remoteHost, path: path, directory: false)
            }
        )
    }
}

// MARK: - Live Steps Checklist Bar (matches agy CLI steps widget)

private struct AgentStepsProgressBar: View {
    let steps: [AgentFeedStep]
    let activeStatus: String?
    let isWorking: Bool
    let fontSize: CGFloat
    @Binding var expanded: Bool
    @Environment(\.workspaceTheme) private var theme

    private var rowFontSize: CGFloat { max(11, fontSize - 1) }
    private var detailFontSize: CGFloat { max(10, fontSize - 2) }
    private var doneCount: Int { steps.filter { $0.status == .done }.count }
    private var allTerminal: Bool { !steps.isEmpty && steps.allSatisfy { $0.status == .done || $0.status == .skipped } }
    private var currentStepTitle: String? { steps.first { $0.status == .inProgress }?.title }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    if isWorking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: allTerminal ? "checkmark.circle.fill" : "checklist")
                            .font(.system(size: rowFontSize))
                            .foregroundStyle(allTerminal ? theme.successColor : theme.secondaryTextColor)
                    }
                    Text("\(doneCount)/\(steps.count) steps")
                        .font(.system(size: rowFontSize, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textColor)
                    if let status = activeStatus ?? currentStepTitle, !status.isEmpty {
                        Text("·")
                            .font(.system(size: rowFontSize))
                            .foregroundStyle(theme.secondaryTextColor)
                        Text(status)
                            .font(.system(size: rowFontSize))
                            .foregroundStyle(theme.secondaryTextColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: max(9, fontSize - 4)))
                        .foregroundStyle(theme.secondaryTextColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-steps-header")

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(steps) { step in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            stepGlyph(step.status)
                                .frame(width: max(14, fontSize), alignment: .center)
                            Text(step.title)
                                .font(.system(size: rowFontSize, design: .monospaced))
                                .foregroundStyle(stepColor(step.status))
                                .strikethrough(step.status == .skipped)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.leading, 14)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.surfaceColor.opacity(0.65))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-steps-bar")
    }

    @ViewBuilder
    private func stepGlyph(_ status: AgentFeedStep.Status) -> some View {
        let dotSize = max(7, fontSize * 0.48)
        switch status {
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: max(10, fontSize - 3), weight: .bold))
                .foregroundStyle(theme.successColor)
        case .inProgress:
            Circle().fill(theme.attentionColor).frame(width: dotSize, height: dotSize)
        case .pending:
            Circle().stroke(theme.secondaryTextColor.opacity(0.6), lineWidth: 1.2).frame(width: dotSize, height: dotSize)
        case .failed:
            Image(systemName: "xmark")
                .font(.system(size: max(10, fontSize - 3), weight: .bold))
                .foregroundStyle(theme.dangerColor)
        case .skipped:
            Text("–")
                .font(.system(size: detailFontSize))
                .foregroundStyle(theme.secondaryTextColor)
        }
    }

    private func stepColor(_ status: AgentFeedStep.Status) -> Color {
        switch status {
        case .inProgress: return theme.attentionColor
        case .failed: return theme.dangerColor
        case .done, .pending, .skipped: return theme.secondaryTextColor
        }
    }
}

// MARK: - Timeline Item Row Views

private struct AgentFeedRow: View {
    let item: AgentFeedItem
    let fontSize: CGFloat
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.agentFeedToolActions) private var toolActions
    @State private var userToggled: Bool?
    @State private var actionError: String?
    @State private var copiedFeedback = false

    private var rowFontSize: CGFloat { max(11, fontSize - 1) }
    private var detailFontSize: CGFloat { max(10, fontSize - 2) }

    var body: some View {
        switch item.kind {
        case .user:
            userRow
        case .thought:
            thoughtRow
        case .assistant:
            assistantRow
        case .tool:
            toolRow
        case .background:
            backgroundRow
        case .compaction:
            compactionRow
        case .status:
            statusRow
        }
    }

    private var userRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("You")
                .font(.system(size: detailFontSize, weight: .semibold))
                .foregroundStyle(theme.secondaryTextColor)
            Text(item.text)
                .font(.system(size: fontSize))
                .foregroundStyle(theme.textColor)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(theme.selectionColor.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        .padding(.top, 4)
    }

    private var thoughtRow: some View {
        let expanded = userToggled ?? false
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.12)) { userToggled = !expanded }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: max(9, fontSize - 4), weight: .semibold))
                        .foregroundStyle(theme.secondaryTextColor)
                    Text("Thought")
                        .font(.system(size: rowFontSize, weight: .medium))
                        .foregroundStyle(theme.secondaryTextColor)
                    if !expanded && !preview.isEmpty {
                        Text(preview)
                            .font(.system(size: rowFontSize))
                            .foregroundStyle(theme.secondaryTextColor.opacity(0.75))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded, !trimmed.isEmpty {
                Text(trimmed)
                    .font(.system(size: rowFontSize, design: .monospaced))
                    .foregroundStyle(theme.secondaryTextColor)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 15)
            }
        }
        .padding(.vertical, 2)
    }

    private var assistantRow: some View {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Group {
            if let attr = try? AttributedString(
                markdown: trimmed,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) {
                Text(attr)
            } else {
                Text(trimmed)
            }
        }
        .font(.system(size: fontSize))
        .foregroundStyle(theme.textColor)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    private var toolRow: some View {
        let status = item.toolStatus ?? .completed
        let autoExpand = status == .inProgress || status == .pending || status == .failed
        let expanded = userToggled ?? autoExpand
        let presentation = ToolOutputPresentation(item: item, isRemote: toolActions.isRemote, canOpenRemoteInVSCode: toolActions.canOpenRemoteInVSCode)
        let hasDetails = (item.diffNew != nil) || presentation.hasOutput || (item.subtitle?.isEmpty == false)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetails else { return }
                withAnimation(.easeInOut(duration: 0.12)) { userToggled = !expanded }
            } label: {
                HStack(spacing: 7) {
                    toolStatusGlyph(status)
                        .frame(width: max(14, fontSize), alignment: .center)
                    Text(item.title ?? item.text)
                        .font(.system(size: rowFontSize, weight: .medium, design: .monospaced))
                        .foregroundStyle(status == .failed ? theme.dangerColor : theme.textColor)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if !expanded, let sub = item.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: detailFontSize, design: .monospaced))
                            .foregroundStyle(theme.secondaryTextColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if let newText = item.diffNew {
                        let added = newText.split(separator: "\n", omittingEmptySubsequences: false).count
                        let removed = (item.diffOld ?? "").isEmpty ? 0 : (item.diffOld ?? "").split(separator: "\n", omittingEmptySubsequences: false).count
                        HStack(spacing: 3) {
                            Text("+\(added)")
                                .foregroundStyle(theme.workingColor)
                            if removed > 0 {
                                Text("-\(removed)")
                                    .foregroundStyle(theme.dangerColor)
                            }
                        }
                        .font(.system(size: detailFontSize, weight: .medium, design: .monospaced))
                    } else if !expanded, let badge = presentation.collapsedBadge {
                        HStack(spacing: 3) {
                            Image(systemName: item.outputFile != nil ? "doc.text" : "ellipsis.rectangle")
                                .font(.system(size: max(9, detailFontSize - 1)))
                            Text(badge)
                        }
                        .font(.system(size: detailFontSize, design: .monospaced))
                        .foregroundStyle(theme.secondaryTextColor)
                        .lineLimit(1)
                    }
                    if hasDetails {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: max(9, fontSize - 4)))
                            .foregroundStyle(theme.secondaryTextColor)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded && hasDetails {
                VStack(alignment: .leading, spacing: 6) {
                    if let sub = item.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: detailFontSize, design: .monospaced))
                            .foregroundStyle(theme.secondaryTextColor)
                            .textSelection(.enabled)
                            .lineLimit(4)
                    }
                    if let newText = item.diffNew {
                        CompactDiffPreview(oldText: item.diffOld, newText: newText, fontSize: detailFontSize)
                    }
                    if let out = presentation.trimmedOutput {
                        ScrollView {
                            Text(out)
                                .font(.system(size: detailFontSize, design: .monospaced))
                                .foregroundStyle(theme.textColor.opacity(0.92))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                        .padding(7)
                        .background(theme.backgroundColor.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(theme.borderColor.opacity(0.45))
                        )
                    }
                    if presentation.showsFooter {
                        toolOutputFooter(presentation)
                    }
                    if let actionError {
                        Text(actionError)
                            .font(.system(size: detailFontSize))
                            .foregroundStyle(theme.attentionColor)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 8)
            }
        }
        .background(theme.surfaceColor.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(status == .failed ? theme.dangerColor.opacity(0.45) : theme.borderColor.opacity(0.7))
        )
    }

    @ViewBuilder
    private func toolOutputFooter(_ presentation: ToolOutputPresentation) -> some View {
        HStack(spacing: 6) {
            if let statusLabel = presentation.statusLabel {
                HStack(spacing: 4) {
                    Image(systemName: item.outputFile != nil ? "doc.text" : (item.outputTruncated == true ? "scissors" : "text.alignleft"))
                        .font(.system(size: max(9, detailFontSize - 1)))
                    Text(statusLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: detailFontSize, design: .monospaced))
                .foregroundStyle(theme.secondaryTextColor)
                .help(item.outputFile ?? statusLabel)
            }

            Spacer(minLength: 4)

            if let secondary = presentation.secondaryAction {
                toolActionButton(secondary, iconOnly: secondary.isCopy)
            }
            if let primary = presentation.primaryAction {
                toolActionButton(primary, prominent: true)
            }
        }
        .padding(.top, 1)
    }

    private func toolActionButton(_ action: ToolOutputPresentation.Action, prominent: Bool = false, iconOnly: Bool = false) -> some View {
        let isCopyDone = copiedFeedback && action.isCopy
        return Button {
            performToolAction(action)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopyDone ? "checkmark" : action.systemImage)
                    .font(.system(size: max(9, detailFontSize - 1), weight: .medium))
                if !iconOnly {
                    Text(isCopyDone ? "Copied" : action.label)
                        .font(.system(size: detailFontSize, weight: prominent ? .medium : .regular))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isCopyDone ? theme.successColor : (prominent ? Color.accentColor : theme.secondaryTextColor))
            .padding(.horizontal, iconOnly ? 6 : 7)
            .padding(.vertical, 3)
            .background(
                (prominent ? Color.accentColor.opacity(0.12) : theme.surfaceColor.opacity(0.9)),
                in: RoundedRectangle(cornerRadius: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(prominent ? Color.accentColor.opacity(0.35) : theme.borderColor.opacity(0.7))
            )
        }
        .buttonStyle(.plain)
        .help(action.help)
        .accessibilityLabel(action.label)
        .accessibilityIdentifier(action.accessibilityID)
    }

    private func performToolAction(_ action: ToolOutputPresentation.Action) {
        actionError = nil
        switch action.kind {
        case .openLocalFile(let path):
            actionError = toolActions.openLocalFile(path)
        case .openFullOutput:
            let full = toolActions.fullText(item.id) ?? item.output ?? ""
            guard !full.isEmpty else {
                actionError = "Full output is no longer available."
                return
            }
            actionError = toolActions.openTextInEditor(full, item.title ?? item.text, item.id)
        case .openPreviewInEditor:
            let text = item.output ?? ""
            guard !text.isEmpty else { return }
            actionError = toolActions.openTextInEditor(text, item.title ?? item.text, item.id)
        case .copyPath(let path):
            toolActions.copyText(path)
            flashCopied()
        case .copyOutput:
            let text = toolActions.fullText(item.id) ?? item.output ?? ""
            guard !text.isEmpty else { return }
            toolActions.copyText(text)
            flashCopied()
        case .openRemoteVSCode(let path):
            actionError = toolActions.openRemoteInVSCode(path)
        }
    }

    private func flashCopied() {
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedFeedback = false
        }
    }

    private var backgroundRow: some View {
        let status = item.toolStatus ?? .inProgress
        return HStack(spacing: 7) {
            toolStatusGlyph(status)
            Text(item.title ?? "Background task")
                .font(.system(size: rowFontSize, weight: .medium))
                .foregroundStyle(theme.textColor)
            if let sub = item.subtitle, !sub.isEmpty {
                Text(sub)
                    .font(.system(size: detailFontSize))
                    .foregroundStyle(theme.secondaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(theme.surfaceColor.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(theme.borderColor.opacity(0.6)))
    }

    private var compactionRow: some View {
        HStack(spacing: 8) {
            Rectangle().fill(theme.borderColor).frame(height: 1)
            Text([item.title ?? "Context compacted", item.subtitle].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: detailFontSize))
                .foregroundStyle(theme.secondaryTextColor)
                .fixedSize()
            Rectangle().fill(theme.borderColor).frame(height: 1)
        }
        .padding(.vertical, 6)
    }

    private var statusRow: some View {
        HStack(spacing: 6) {
            Image(systemName: item.title == "Error" ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.system(size: rowFontSize))
                .foregroundStyle(item.title == "Error" ? theme.dangerColor : theme.secondaryTextColor)
            Text(item.text)
                .font(.system(size: rowFontSize))
                .foregroundStyle(item.title == "Error" ? theme.dangerColor : theme.secondaryTextColor)
                .textSelection(.enabled)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func toolStatusGlyph(_ status: AgentFeedItem.ToolStatus) -> some View {
        let dotSize = max(7, fontSize * 0.48)
        let glyphSize = max(11, fontSize - 2)
        switch status {
        case .pending:
            Image(systemName: "clock").font(.system(size: glyphSize)).foregroundStyle(theme.attentionColor)
        case .inProgress:
            ProgressView().controlSize(.mini)
        case .completed:
            Circle().fill(theme.successColor).frame(width: dotSize, height: dotSize)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: glyphSize)).foregroundStyle(theme.dangerColor)
        case .cancelled:
            Image(systemName: "minus.circle").font(.system(size: glyphSize)).foregroundStyle(theme.secondaryTextColor)
        }
    }
}

/// Compact inline green/red diff preview for file write/edit tool cards.
private struct CompactDiffPreview: View {
    let oldText: String?
    let newText: String
    let fontSize: CGFloat
    @Environment(\.workspaceTheme) private var theme

    private struct DiffLine: Identifiable {
        let id: Int
        let prefix: String
        let text: String
        let isAdded: Bool
    }

    private var lines: [DiffLine] {
        var result: [DiffLine] = []
        var idx = 0
        if let oldText, !oldText.isEmpty {
            for line in oldText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(18) {
                result.append(DiffLine(id: idx, prefix: "-", text: String(line), isAdded: false))
                idx += 1
            }
        }
        for line in newText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).prefix(24) {
            result.append(DiffLine(id: idx, prefix: "+", text: String(line), isAdded: true))
            idx += 1
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(lines) { line in
                Text(line.prefix + " " + line.text)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(line.isAdded ? theme.successColor : theme.dangerColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background((line.isAdded ? theme.successColor : theme.dangerColor).opacity(0.08))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.borderColor.opacity(0.5)))
    }
}

// MARK: - Tool Output Actions & Presentation

struct AgentFeedToolActions {
    var isRemote: Bool = false
    var canOpenRemoteInVSCode: Bool = false
    var openLocalFile: @MainActor (String) -> String? = { _ in nil }
    var openTextInEditor: @MainActor (_ text: String, _ title: String?, _ itemID: String) -> String? = { _, _, _ in nil }
    var fullText: @MainActor (_ itemID: String) -> String? = { _ in nil }
    var copyText: @MainActor (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    var openRemoteInVSCode: @MainActor (String) -> String? = { _ in nil }
}

private struct AgentFeedToolActionsKey: EnvironmentKey {
    static let defaultValue = AgentFeedToolActions()
}

extension EnvironmentValues {
    var agentFeedToolActions: AgentFeedToolActions {
        get { self[AgentFeedToolActionsKey.self] }
        set { self[AgentFeedToolActionsKey.self] = newValue }
    }
}

/// Pure presentation model for a tool row's result footer and badges, keeping local vs.
/// remote path boundaries and truncation messaging directly testable.
struct ToolOutputPresentation: Equatable {
    struct Action: Equatable {
        enum Kind: Equatable {
            case openLocalFile(String)
            case openFullOutput
            case openPreviewInEditor
            case copyPath(String)
            case copyOutput
            case openRemoteVSCode(String)
        }
        let kind: Kind
        let label: String
        let systemImage: String
        let help: String
        let accessibilityID: String
        var isCopy: Bool {
            switch kind {
            case .copyPath, .copyOutput: return true
            default: return false
            }
        }
    }

    let trimmedOutput: String?
    let hasOutput: Bool
    let collapsedBadge: String?
    let statusLabel: String?
    let primaryAction: Action?
    let secondaryAction: Action?

    var showsFooter: Bool { statusLabel != nil || primaryAction != nil || secondaryAction != nil }

    init(item: AgentFeedItem, isRemote: Bool, canOpenRemoteInVSCode: Bool = false) {
        let trimmed = item.output?.trimmingCharacters(in: .newlines)
        let nonEmptyOutput = (trimmed?.isEmpty == false) ? trimmed : nil
        self.trimmedOutput = nonEmptyOutput

        let filePath = (item.outputFile?.isEmpty == false) ? item.outputFile : nil
        let fileName = filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "output.txt"
        let truncated = item.outputTruncated == true
        self.hasOutput = nonEmptyOutput != nil || filePath != nil

        let sizeLabel = item.outputFileBytes.map(Self.formatByteCount)
        if let filePath {
            self.collapsedBadge = sizeLabel ?? fileName
            if isRemote {
                if truncated {
                    self.statusLabel = sizeLabel.map { "Truncated · \($0) on host" } ?? "Saved on host"
                } else {
                    self.statusLabel = sizeLabel.map { "\($0) on host" } ?? "Saved on host"
                }
                if canOpenRemoteInVSCode {
                    self.primaryAction = Action(
                        kind: .openRemoteVSCode(filePath),
                        label: "Open in VS Code",
                        systemImage: "arrow.up.forward.app",
                        help: "Open \(filePath) on the remote host in VS Code",
                        accessibilityID: "tool-open-remote-vscode"
                    )
                    self.secondaryAction = Action(
                        kind: .copyPath(filePath),
                        label: "Copy path",
                        systemImage: "doc.on.doc",
                        help: "Copy remote path \(filePath)",
                        accessibilityID: "tool-copy-path"
                    )
                } else {
                    self.primaryAction = Action(
                        kind: .copyPath(filePath),
                        label: "Copy path",
                        systemImage: "doc.on.doc",
                        help: "Copy remote path \(filePath)",
                        accessibilityID: "tool-copy-path"
                    )
                    self.secondaryAction = nonEmptyOutput != nil ? Action(
                        kind: .openPreviewInEditor,
                        label: "Open preview",
                        systemImage: "arrow.up.forward.app",
                        help: "Open the synced output preview in your default editor",
                        accessibilityID: "tool-open-preview"
                    ) : nil
                }
            } else {
                if truncated {
                    self.statusLabel = sizeLabel.map { "Truncated · \($0)" } ?? "Truncated · \(fileName)"
                } else {
                    self.statusLabel = sizeLabel ?? fileName
                }
                self.primaryAction = Action(
                    kind: .openLocalFile(filePath),
                    label: "Open \(fileName)",
                    systemImage: "arrow.up.forward.app",
                    help: "Open \(filePath) in default editor",
                    accessibilityID: "tool-open-output-file"
                )
                self.secondaryAction = Action(
                    kind: .copyPath(filePath),
                    label: "Copy path",
                    systemImage: "doc.on.doc",
                    help: "Copy \(filePath)",
                    accessibilityID: "tool-copy-path"
                )
            }
        } else if truncated {
            let shown = nonEmptyOutput?.count ?? 0
            if let total = item.outputTotalChars, total > shown {
                self.collapsedBadge = "truncated"
                self.statusLabel = "\(Self.formatCount(shown)) / \(Self.formatCount(total)) chars"
            } else {
                self.collapsedBadge = "truncated"
                self.statusLabel = "Output truncated"
            }
            if isRemote {
                self.primaryAction = nonEmptyOutput != nil ? Action(
                    kind: .openPreviewInEditor,
                    label: "Open preview",
                    systemImage: "arrow.up.forward.app",
                    help: "Open the synced output preview in your default editor",
                    accessibilityID: "tool-open-preview"
                ) : nil
                self.secondaryAction = nonEmptyOutput != nil ? Action(
                    kind: .copyOutput,
                    label: "Copy",
                    systemImage: "doc.on.doc",
                    help: "Copy output preview",
                    accessibilityID: "tool-copy-output"
                ) : nil
            } else {
                self.primaryAction = Action(
                    kind: .openFullOutput,
                    label: "Open full output",
                    systemImage: "arrow.up.forward.app",
                    help: "Save full tool output to a temporary file and open in default editor",
                    accessibilityID: "tool-open-full-output"
                )
                self.secondaryAction = Action(
                    kind: .copyOutput,
                    label: "Copy",
                    systemImage: "doc.on.doc",
                    help: "Copy full output",
                    accessibilityID: "tool-copy-output"
                )
            }
        } else if let nonEmptyOutput, nonEmptyOutput.count > 600 || nonEmptyOutput.split(separator: "\n", omittingEmptySubsequences: false).count > 12 {
            self.collapsedBadge = nil
            self.statusLabel = "\(Self.formatCount(nonEmptyOutput.count)) chars"
            self.primaryAction = Action(
                kind: .openPreviewInEditor,
                label: "Open in editor",
                systemImage: "arrow.up.forward.app",
                help: "Open output in default editor",
                accessibilityID: "tool-open-editor"
            )
            self.secondaryAction = Action(
                kind: .copyOutput,
                label: "Copy",
                systemImage: "doc.on.doc",
                help: "Copy output",
                accessibilityID: "tool-copy-output"
            )
        } else {
            self.collapsedBadge = nil
            self.statusLabel = nil
            self.primaryAction = nil
            self.secondaryAction = nil
        }
    }

    static func formatByteCount(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(max(0, bytes)))
    }

    static func formatCount(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }
}
