import Observation
import SwiftUI
import YmuxProtocol

/// A goal's agents and typing into one of them (#396, feature `session.prompt`): the goal page's
/// Agents row lists the lead and workers with what each is doing, as the Mac's goal page shows
/// them, and one of them can be sent a prompt. It gets exactly what was typed, as if typed at its
/// terminal on the Mac: nothing of ymux's goes with it, and its CLI does with it what it does
/// with typed text (Claude Code holds it while it works; Codex and pi take it into the turn).
/// An agent in the Mac's panel also has its conversation there (`AgentConversationView`).
enum AgentList {
    /// The lead first, then working agents, those that need you, and the rest, in the Mac's order.
    static func ordered(_ agents: [HostAPI.AgentStatus]) -> [HostAPI.AgentStatus] {
        func rank(_ a: HostAPI.AgentStatus) -> Int { a.isLead ? 0 : a.phase == "needsYou" ? 1 : a.phase == "running" ? 2 : 3 }
        return agents.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
    /// The goal page's one-line summary: "Lead working · 2 of 5 workers working · 1 needs you".
    static func summary(_ agents: [HostAPI.AgentStatus]) -> String {
        let lead = agents.first(where: \.isLead), workers = agents.filter { !$0.isLead }
        var parts: [String] = []
        if let lead { parts.append("Lead " + word(lead)) }
        if !workers.isEmpty {
            let working = workers.filter { $0.phase == "running" }.count
            parts.append(working > 0 ? "\(working) of \(workers.count) \(workers.count == 1 ? "worker" : "workers") working" : "\(workers.count) \(workers.count == 1 ? "worker" : "workers")")
        }
        let needs = agents.filter { $0.phase == "needsYou" }.count
        if needs > 0 { parts.append("\(needs) \(needs == 1 ? "needs" : "need") you") }
        return parts.joined(separator: " · ")
    }
    static func word(_ a: HostAPI.AgentStatus) -> String {
        if a.hibernated == true { return "hibernated" }
        switch a.phase { case "running": return "working"; case "needsYou": return "needs you"; case "waiting": return "waiting"; case "idle": return "idle"; default: return "status unknown" }
    }
    static func provider(_ a: HostAPI.AgentStatus) -> String {
        switch a.provider { case "claude": "Claude"; case "codex": "Codex"; case "pi": "pi"; case "agy": "Antigravity"; default: "Agent" }
    }
    /// What sending does now, said before sending: nil when it simply starts a turn.
    static func note(_ a: HostAPI.AgentStatus) -> String? {
        if a.hibernated == true { return "It's hibernated: sending resumes it first, then gives it your text." }
        guard a.phase == "running" || a.phase == "needsYou" || a.phase == "waiting" else { return nil }
        // Without a terminal every one of them reads it at its next step.
        if a.panel == true, a.provider != "agy" { return "It's working. It reads what you send during this turn." }
        switch a.provider {
        case "claude": return "It's working. Claude Code holds what you send for its next turn, as it does with text typed in its terminal."
        case "agy": return "It's working. Antigravity takes your text at its next model call in this turn."
        case "codex", "pi": return "It's working. What you send joins its current turn, as pressing Return does in its terminal."
        default: return "It's working. Its terminal decides what happens to what you send."
        }
    }
}

/// What became of a prompt the phone sent.
enum AgentPromptResult: Equatable {
    case sent(String), failed(String), noAnswer
    /// The words for `CommandResult.outcome`.
    static func outcome(_ outcome: String) -> AgentPromptResult {
        switch outcome {
        case HostAPI.SessionPromptOutcome.queued.rawValue: return .sent("Sent. Claude Code starts it when the current turn ends.")
        case HostAPI.SessionPromptOutcome.steered.rawValue: return .sent("Sent into its current turn.")
        default: return .sent("Sent. Its turn started.")
        }
    }
    var isSent: Bool { if case .sent = self { true } else { false } }
    var text: String {
        switch self {
        case .sent(let text): text
        case .failed(let reason): "Not sent: " + reason
        case .noAnswer: "Your Mac didn't answer. Send again: if it got the first one, it won't type it twice."
        }
    }
}

/// What's typed for one agent, and what became of the last prompt.
@MainActor @Observable final class AgentPromptDraft {
    var text = "" { didSet { if pending?.text != text { pending = nil } } }
    private(set) var sending = false
    private(set) var result: AgentPromptResult?
    private(set) var sentCount = 0
    /// Kept until the Mac answers, so sending again after no answer can't type it twice.
    @ObservationIgnored private var pending: (requestID: String, text: String)?

    func blocker(_ model: AppModel, _ agent: HostAPI.AgentStatus?) -> String? { model.connection != .connected ? "Connect to your Mac to send." : agent?.promptBlocker }
    func canSend(_ model: AppModel, _ agent: HostAPI.AgentStatus?) -> Bool {
        !sending && agent != nil && blocker(model, agent) == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func send(_ model: AppModel, goalID: String, agentID: String) async {
        let typed = text
        let requestID = pending?.text == typed ? pending!.requestID : UUID().uuidString
        pending = (requestID, typed); sending = true
        let outcome = await model.promptAgent(goalID: goalID, sessionID: agentID, text: typed, requestID: requestID)
        sending = false; result = outcome
        switch outcome {
        case .sent: pending = nil; sentCount += 1; if text == typed { text = "" }
        case .failed: pending = nil
        case .noAnswer: break
        }
    }
}

/// The goal page's row that opens its agents.
struct AgentsRow: View {
    let model: AppModel
    let goalID: String
    let agents: [HostAPI.AgentStatus]
    var body: some View {
        NavigationLink { AgentsView(model: model, goalID: goalID) } label: {
            HStack(spacing: 10) {
                Image(systemName: "person.2").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Agents").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(AgentList.summary(agents)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("goalAgentsRow")
    }
}

/// A dot for an agent's state, in the goal list's colours: orange needs you, green working, blue
/// waiting for reports, gray otherwise; a moon when hibernated.
struct AgentDot: View {
    let agent: HostAPI.AgentStatus
    var body: some View {
        Group {
            if agent.hibernated == true { Image(systemName: "moon.zzz.fill").font(.caption).foregroundStyle(.secondary) }
            else { Circle().fill(color).frame(width: 10, height: 10) }
        }
        .frame(width: 16, height: 16).accessibilityHidden(true)
    }
    private var color: Color {
        switch agent.phase { case "needsYou": .orange; case "running": .green; case "waiting": .blue; case "idle": .gray; default: .gray.opacity(0.4) }
    }
}

struct AgentsView: View {
    let model: AppModel
    let goalID: String
    private var agents: [HostAPI.AgentStatus] { AgentList.ordered(model.goals.first { $0.id == goalID }?.agents ?? []) }
    private var footer: String {
        let panels = model.supports(.sessionTimeline) ? agents.filter { $0.panel == true }.count : 0
        let terminal = "Send one a prompt: it gets exactly what you type, as if you typed it in its terminal on the Mac."
        if panels == 0 { return terminal }
        return panels == agents.count ? "Open one to read its conversation and write to it." : "Those marked with a speech bubble have their conversation here. The others run in a terminal on the Mac: they get exactly what you type, as if you typed it there."
    }
    var body: some View {
        List {
            Section {
                ForEach(agents) { agent in
                    NavigationLink { AgentPage(model: model, goalID: goalID, agentID: agent.id) } label: { AgentRowView(agent: agent) }
                        .accessibilityIdentifier("agent-" + agent.title)
                }
            } footer: {
                Text(footer)
            }
        }
        .overlay { if agents.isEmpty { ContentUnavailableView("No agents", systemImage: "person.2", description: Text("This goal has no agents at work.")) } }
        .navigationTitle("Agents")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.refresh() }
    }
}

struct AgentRowView: View {
    let agent: HostAPI.AgentStatus
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AgentDot(agent: agent).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(agent.title).font(.body.weight(.medium)).lineLimit(2)
                    if agent.panel == true { Image(systemName: "bubble.left").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Conversation") }
                }
                Text([agent.role, AgentList.provider(agent), agent.phaseTitle].joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if let detail = agent.detail { Text(detail).font(.caption).foregroundStyle(.orange) }
                if let blocker = agent.promptBlocker { Text(blocker).font(.caption).foregroundStyle(.secondary).italic() }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct AgentPromptView: View {
    let model: AppModel
    let goalID: String
    let agentID: String
    @State private var draft = AgentPromptDraft()
    @FocusState private var focused: Bool

    private var agent: HostAPI.AgentStatus? { model.agent(agentID, goalID: goalID) }
    private var blocker: String? { draft.blocker(model, agent) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let agent {
                    HStack(alignment: .top, spacing: 10) {
                        AgentDot(agent: agent).padding(.top, 3)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(agent.title).font(.title3.bold())
                            Text([agent.role, AgentList.provider(agent) + (agent.model.map { " " + $0 } ?? ""), agent.phaseTitle].joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("agentStatus")
                            if let detail = agent.detail { Text(detail).font(.subheadline).foregroundStyle(.orange) }
                        }
                    }
                } else {
                    Text("This agent is no longer one of the goal's.").foregroundStyle(.secondary)
                }
                if let blocker {
                    Label(blocker, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange).accessibilityIdentifier("agentBlocker")
                } else if let agent, let note = AgentList.note(agent) {
                    Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("agentNote")
                }
                ZStack(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text("Your prompt, exactly as it should arrive").foregroundStyle(.tertiary).padding(.horizontal, 5).padding(.vertical, 8).allowsHitTesting(false)
                    }
                    TextEditor(text: $draft.text)
                        .focused($focused)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 160)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("agentPrompt")
                }
                .padding(6)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                if let result = draft.result {
                    Label(result.text, systemImage: result.isSent ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(.callout)
                        .foregroundStyle(result.isSent ? Color.green : .red)
                        .accessibilityIdentifier("agentResult")
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Send to Agent")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button { focused = false; Task { await draft.send(model, goalID: goalID, agentID: agentID) } } label: { if draft.sending { ProgressView() } else { Text("Send") } }
                    .disabled(!draft.canSend(model, agent)).accessibilityIdentifier("agentSend")
            }
        }
    }
}
