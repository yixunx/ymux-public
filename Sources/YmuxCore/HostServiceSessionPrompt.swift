import Foundation
import YmuxProtocol

/// `session.prompt` and the goal summaries' `agents` (feature `session.prompt`, #396).
@MainActor extension HostService {
    /// How many answered prompts are kept to recognise a repeat. Only in memory: the phone sends a
    /// prompt only while connected and repeats it only when that connection lost the answer.
    static let rememberedSessionPrompts = 200

    /// What every goal's agent list needs, worked out once per batch: the host lists every open
    /// goal's agents on each change, so nothing here may scan all sessions or goals per goal.
    struct AgentContext {
        var titles: [String: String]
        var canStart: [AgentProvider: Bool]
        var attention: [String: String]
        @MainActor init(_ model: Coordinator) {
            titles = Dictionary((model.state.goals ?? []).map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
            canStart = Dictionary(uniqueKeysWithValues: AgentProvider.allCases.map { ($0, model.canStartWork(provider: $0)) })
            // One that holds the agent up goes first, as in `requestTitle`.
            attention = Dictionary((model.attention.filter(\.holdsAgent) + model.attention).map { ($0.sessionID, $0.title) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// The goal's lead and workers, and its subgoals', as the phone lists them.
    func agentStatuses(_ goal: Goal, _ context: AgentContext) -> [HostAPI.AgentStatus] {
        let view = model.view
        var seen = Set<String>(), sessions: [Session] = []
        for member in view.goalFamily(goal) {
            for indexed in view.goalAssociatedSessions(member) {
                // The current session, not the hierarchy index's copy.
                let s = view.session(indexed.id) ?? indexed
                if !s.archived, !s.isHistoryOnly, seen.insert(s.id).inserted { sessions.append(s) }
            }
        }
        return sessions.map { s in
            let phase = view.phase(of: s), hibernated = s.isHibernated
            let tasks = view.claudeBackgroundTasks[s.id] ?? []
            let detail = context.attention[s.id] ?? (phase == .running && s.activeTurn == nil && !tasks.isEmpty ? (tasks.count == 1 ? "Background task: " + tasks[0] : "\(tasks.count) background tasks") : nil)
            // Mark as Done's words (`runningAgentRole`), with the goal looked up once.
            var role = s.coordinatorGoalID != nil ? "Lead" : "Worker"
            if let own = view.goalID(of: s), own != goal.id, let title = context.titles[own] { role += " of " + title }
            var status = HostAPI.AgentStatus(id: s.id, title: s.title, role: role, isLead: s.id == goal.managerID && s.coordinatorGoalID == goal.id,
                                       provider: s.provider.rawValue, model: s.modelChoice?.model, phase: Self.name(phase),
                                       phaseTitle: hibernated ? "Hibernated" : phase.title, detail: detail, hibernated: hibernated ? true : nil,
                                       promptBlocker: model.sessionPromptBlocker(s, canStart: context.canStart[s.provider] ?? false))
            status.panel = s.usesNativeFeed ? true : nil
            return status
        }
    }

    func sessionPrompt(_ p: HostAPI.SessionPrompt) async throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID), key = p.goalID + "\n" + p.sessionID + "\n" + p.text
        if let earlier = sessionPrompts[id] {
            guard earlier.key == key else { throw HostAPI.Failure(.requestConflict, "This requestID was used for another prompt") }
            var result = try await earlier.task.value; result.duplicate = true
            return result
        }
        guard let goal = model.state.goals?.first(where: { $0.id == p.goalID }) else { throw HostAPI.Failure(.notFound, "No goal \(p.goalID)") }
        // Only the goal's own agents: not the goal manager, a quick chat or another goal's.
        guard model.goalCanvasSessions(goal.id).contains(where: { $0.id == p.sessionID && !$0.archived && !$0.isHistoryOnly }) else { throw HostAPI.Failure(.notFound, "That agent isn't one of this goal's") }
        let model = self.model, session = p.sessionID, text = p.text, goalID = p.goalID
        let task = Task { @MainActor () throws -> HostAPI.CommandResult in
            let outcome = try await model.promptSession(session, text: text)
            return HostAPI.CommandResult(outcome: outcome.rawValue, duplicate: false, goalID: goalID)
        }
        sessionPrompts[id] = (key, task); sessionPromptOrder.append(id)
        if sessionPromptOrder.count > Self.rememberedSessionPrompts { sessionPrompts[sessionPromptOrder.removeFirst()] = nil }
        do { return try await task.value }
        catch {
            // Nothing was typed: a repeat may try again. One that may have been is answered the same again.
            if !(error is SessionPromptUnconfirmed), sessionPrompts[id]?.key == key { sessionPrompts[id] = nil; sessionPromptOrder.removeAll { $0 == id } }
            throw error
        }
    }
}
