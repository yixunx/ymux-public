import Observation
import SwiftUI
import YmuxProtocol

/// An agent that shows in ymux's panel on the Mac (Antigravity always; Claude Code, Codex and Pi when the user chose
/// it), with its conversation on the phone (feature `session.timeline`): the end of it as the panel shows it, what the
/// agent does now, its open requests, and a box to write to it.
struct AgentPage: View {
    let model: AppModel
    let goalID: String
    let agentID: String
    private var agent: HostAPI.AgentStatus? { model.agent(agentID, goalID: goalID) }
    var body: some View {
        if agent?.panel == true, model.supports(.sessionTimeline) { AgentConversationView(model: model, goalID: goalID, agentID: agentID) }
        else { AgentPromptView(model: model, goalID: goalID, agentID: agentID) }
    }
}

/// Follows one agent's conversation while it's on screen: each request waits at the Mac until there's something new.
@MainActor @Observable final class AgentConversation {
    private(set) var turns: [FeedTurn] = []
    private(set) var steps: [AgentFeedStep] = []
    private(set) var activeStatus: String?
    /// Older items the Mac has and the phone doesn't get.
    private(set) var earlier = 0
    private(set) var loaded = false
    private(set) var problem: String?
    @ObservationIgnored private var known: HostAPI.SessionFeedSnapshot?
    @ObservationIgnored private let cache = FeedPresentationCache()
    @ObservationIgnored var isWorking = false { didSet { if isWorking != oldValue { build() } } }

    func follow(_ model: AppModel, goalID: String, sessionID: String) async {
        while !Task.isCancelled {
            do {
                let next = try await model.agentTimeline(goalID: goalID, sessionID: sessionID, known: known)
                if Task.isCancelled { return }
                take(next)
            } catch let failure as HostAPI.Failure {
                problem = failure.message; known = nil
                try? await Task.sleep(for: .seconds(4))
            } catch {
                // Offline or no answer: what's shown stays, and the connection's own dot says so.
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    /// An answer has everything, or what's new since what the phone has.
    func take(_ next: HostAPI.SessionFeedSnapshot) {
        guard let items = next.items(changing: known?.items ?? []) else { known = nil; return }
        let same = loaded && next.base != nil && next.items.isEmpty && next.revision == known?.revision
        var whole = next; whole.items = items; whole.base = nil; known = whole
        loaded = true; problem = nil
        guard !same else { return }
        steps = next.steps ?? []; activeStatus = next.activeStatus; earlier = next.earlier ?? 0
        build()
    }
    private func build() {
        turns = FeedPresentation.build(items: known?.items ?? [], options: .init(isActiveTurn: isWorking, isRemote: true), cache: cache).turns
    }
}

struct AgentConversationView: View {
    let model: AppModel
    let goalID: String
    let agentID: String
    @State private var conversation = AgentConversation()
    @State private var draft = AgentPromptDraft()
    /// Groups and rows the user opened.
    @State private var open: Set<String> = []
    @State private var following = true
    @FocusState private var composing: Bool

    private var agent: HostAPI.AgentStatus? { model.agent(agentID, goalID: goalID) }
    private var working: Bool { agent.map { ["running", "needsYou"].contains($0.phase) } ?? false }
    private var cards: [HostAPI.PendingApproval] { (model.goals.first { $0.id == goalID }?.cards ?? []).filter { $0.sessionID == agentID } }

    /// What the user taps stays under their finger.
    private var opening: Binding<Set<String>> { Binding { open } set: { following = false; open = $0 } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Eager, as a discussion is: its height must be exact for the bottom to stay put.
                VStack(alignment: .leading, spacing: 14) {
                    if conversation.earlier > 0 {
                        Text("Earlier parts of this conversation are on your Mac.")
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).accessibilityIdentifier("agentEarlier")
                    }
                    ForEach(conversation.turns) { turn in
                        ForEach(turn.blocks) { AgentBlockView(block: $0, open: opening) }
                    }
                    if conversation.turns.isEmpty { empty }
                    if conversation.steps.contains(where: { $0.status != .done && $0.status != .skipped }) { AgentStepsView(steps: conversation.steps) }
                    ForEach(cards) { PhoneApprovalCard(model: model, approval: $0) }
                    if working, cards.isEmpty { WorkingLine(text: conversation.activeStatus ?? "Working…").accessibilityIdentifier("agentWorking") }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(EntrySeparation.pageMargin)
            }
            .modifier(FollowsTheEnd(following: $following)).modifier(SolidBar())
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: cards.map(\.id)) { proxy.scrollTo("bottom") }
            .onChange(of: draft.sentCount) { withAnimation { proxy.scrollTo("bottom") } }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(agent?.title ?? "Agent")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(agent?.title ?? "Agent").font(.headline).lineLimit(1)
                    if let agent {
                        HStack(spacing: 5) {
                            AgentDot(agent: agent).scaleEffect(0.7).frame(width: 10, height: 10)
                            Text([AgentList.provider(agent), agent.phaseTitle].joined(separator: " · "))
                        }
                        .font(.caption2).foregroundStyle(.secondary).accessibilityElement(children: .combine).accessibilityIdentifier("agentStatus")
                    }
                }
            }
        }
        .task(id: model.connection == .connected) {
            guard model.connection == .connected else { return }
            await conversation.follow(model, goalID: goalID, sessionID: agentID)
        }
        .onChange(of: working, initial: true) { conversation.isWorking = working }
    }

    @ViewBuilder private var empty: some View {
        if let problem = conversation.problem { Text(problem).foregroundStyle(.secondary) }
        else if conversation.loaded { Text("No messages yet.").foregroundStyle(.secondary).accessibilityIdentifier("agentEmpty") }
        else { WorkingLine(text: model.connection == .connected ? "Loading the conversation…" : "The conversation loads once ymux on your Mac is reachable.") }
    }

    private var blocker: String? { draft.blocker(model, agent) }
    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let blocker {
                Label(blocker, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange).accessibilityIdentifier("agentBlocker")
            } else if composing || !draft.text.isEmpty, let agent, let note = AgentList.note(agent) {
                Text(note).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("agentNote")
            }
            // What was sent shows in the conversation.
            if let result = draft.result, !result.isSent { Text(result.text).font(.caption).foregroundStyle(.red).accessibilityIdentifier("agentResult") }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message " + (agent.map(AgentList.provider) ?? "the agent"), text: $draft.text, axis: .vertical)
                    .lineLimit(1...8).textFieldStyle(.roundedBorder).focused($composing).accessibilityIdentifier("agentPrompt")
                Button {
                    composing = false
                    Task { await draft.send(model, goalID: goalID, agentID: agentID) }
                } label: { if draft.sending { ProgressView().frame(width: 28, height: 28) } else { Image(systemName: "arrow.up.circle.fill").font(.title) } }
                    .disabled(!draft.canSend(model, agent)).accessibilityLabel("Send").accessibilityIdentifier("agentSend")
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }
}

/// Opens at the end and stays there while text comes in; once the user scrolled up or opened a row, the page stays where
/// they read. Before iOS 18 a bottom anchor also moves a page that's scrolled up.
private struct FollowsTheEnd: ViewModifier {
    @Binding var following: Bool
    private struct End: Equatable { var height: CGFloat, isShown: Bool }
    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset).defaultScrollAnchor(following ? .bottom : .top, for: .sizeChanges)
                .onScrollGeometryChange(for: End.self) {
                    End(height: $0.contentSize.height, isShown: $0.visibleRect.maxY - $0.contentInsets.bottom >= $0.contentSize.height - 40)
                } action: { following = $1.isShown }
        } else { content.defaultScrollAnchor(.bottom) }
    }
}
/// The state under the title is too small to read over text that scrolls behind it.
private struct SolidBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.scrollEdgeEffectStyle(.hard, for: .top) } else { content.toolbarBackground(.visible, for: .navigationBar) }
    }
}

/// A message, a run of tool calls, or a line about the conversation, as the Mac's panel groups them.
struct AgentBlockView: View {
    let block: FeedBlock
    @Binding var open: Set<String>
    var body: some View {
        switch block {
        case .user(_, _, let message):
            VStack(alignment: .leading, spacing: 6) {
                if !message.cleanedText.isEmpty { Text(message.cleanedText).textSelection(.enabled) }
                ForEach(message.attachments) { Label($0.displayName, systemImage: $0.isImage ? "photo" : "paperclip").font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12).modifier(YourBand())
            .accessibilityElement(children: .combine).accessibilityIdentifier("agentUser")
        case .assistant(_, let text, _): MarkdownView(text)
        case .singleWork(let row): AgentWorkRow(row: row, open: $open)
        case .workGroup(let group): groupView(group)
        case .background(_, let title, let subtitle, let status, _):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                AgentWorkMark(failed: status == .failed, running: status == .inProgress, waiting: status == .pending)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline)
                    if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
        case .compaction(_, let label, _):
            HStack(spacing: 8) { line; Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(); line }
        case .status(_, let text, let isError, _): Text(text).font(.caption).foregroundStyle(isError ? .red : .secondary)
        }
    }
    private var line: some View { Rectangle().fill(Color(.separator)).frame(height: 1) }

    private func groupView(_ group: FeedWorkGroup) -> some View {
        let shown = open.contains(group.id)
        return VStack(alignment: .leading, spacing: 8) {
            Button { open.formSymmetricDifference([group.id]) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).rotationEffect(.degrees(shown ? 90 : 0))
                    Text(shown ? group.expandedSummary : group.collapsedSummary).multilineTextAlignment(.leading)
                    if group.failureCount > 0 { Text("\(group.failureCount) failed").foregroundStyle(.red) }
                    Spacer(minLength: 0)
                }
                .font(.subheadline).foregroundStyle(.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("agentWorkGroup")
            ForEach(shown ? group.rows : group.surfacedCollapsedRows) { AgentWorkRow(row: $0, open: $open).padding(.leading, 14) }
        }
    }
}

/// A tool call or a thought; a tap shows what it was given, what it changed and what came out.
struct AgentWorkRow: View {
    let row: FeedWorkRow
    @Binding var open: Set<String>
    private var shown: Bool { open.contains(row.id) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { if row.hasDetails { open.formSymmetricDifference([row.id]) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    AgentWorkMark(failed: row.isFailed, running: row.isInProgress, waiting: row.isPending)
                    (Text(row.verb + " ").foregroundStyle(.secondary)
                        + Text(row.isThought ? row.thoughtPreview : row.object).font(row.objectIsMonospace ? .system(.footnote, design: .monospaced) : .subheadline))
                        .lineLimit(shown ? nil : 2).multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if let diff = row.diff {
                        (Text("+\(diff.addedCount)").foregroundStyle(.green) + Text(" −\(diff.removedCount)").foregroundStyle(.red)).font(.caption.monospacedDigit()).fixedSize()
                    }
                }
                .font(.subheadline).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("agentWork")
            if !shown, let error = row.firstErrorLine { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2).padding(.leading, 20) }
            if shown { details.padding(.leading, 20) }
        }
    }
    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if row.isThought { Text(row.thoughtText).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
            if let target = row.fullTarget, !target.isEmpty, target != row.object { code(Text(target)) }
            if row.hasArguments { code(Text(row.argumentsLines.joined(separator: "\n"))) }
            if let diff = row.diff, !diff.lines.isEmpty { code(changes(diff)) }
            if !row.outputLines.isEmpty { code(Text(row.outputLines.joined(separator: "\n"))).accessibilityIdentifier("agentOutput") }
            if row.item.outputTruncated == true { Text("The whole output is on your Mac.").font(.caption2).foregroundStyle(.secondary) }
        }
    }
    private func changes(_ diff: FeedDiff) -> Text {
        diff.lines.reduce(Text("")) { text, line in
            text + Text((line.id == diff.lines.first?.id ? "" : "\n") + line.prefix + " " + line.text)
                .foregroundStyle(line.kind == .added ? .green : line.kind == .removed ? .red : .secondary)
        }
    }
    /// Long lines wrap: the phone is narrow, and a sideways scroll inside the page is awkward.
    private func code(_ text: Text) -> some View {
        text.font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AgentWorkMark: View {
    let failed: Bool, running: Bool, waiting: Bool
    var body: some View {
        Image(systemName: failed ? "xmark" : running ? "circle.dotted" : waiting ? "circle" : "checkmark")
            .font(.caption2.weight(.semibold)).foregroundStyle(failed ? Color.red : running ? .accentColor : .secondary).frame(width: 14)
            .accessibilityLabel(failed ? "Failed" : running ? "Running" : waiting ? "Waiting" : "Done")
    }
}

/// The agent's own checklist while it isn't done with it.
struct AgentStepsView: View {
    let steps: [AgentFeedStep]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Steps · \(steps.filter { $0.status == .done }.count) of \(steps.count) done").font(.caption).foregroundStyle(.secondary)
            ForEach(steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    AgentWorkMark(failed: step.status == .failed, running: step.status == .inProgress, waiting: step.status == .pending)
                    Text(step.title).strikethrough(step.status == .skipped).foregroundStyle(step.status == .inProgress ? .primary : .secondary)
                }.font(.subheadline)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain).accessibilityIdentifier("agentSteps")
    }
}
