import Foundation

/// Marking a goal done while its agents are still running (#269). Mark as Done never
/// stops agents by itself: stopping one mid-step can leave half-edited files, a git
/// operation or a lock behind. When the goal's lead or a worker (of the goal or its
/// subgoals) is running, the Mac asks first: let them finish, which is what marking
/// done always did, or stop them too. Stopping interrupts each one through the
/// ordinary interrupt path; once it settles, the usual cleanup retires the worker and
/// parks the lead's terminal (#82, #158). A finished goal starts no new turns for its
/// agents, so an interrupted lead gets no review of it.
extension WorkspaceView {
    /// Whether an agent is doing something you'd call running: a turn in progress
    /// (including one asking for your answer or waiting for messages), a session still
    /// being created, or Claude Code background tasks still going after its turn ended.
    /// The local host also counts a dispatch or model change on its way
    /// (`Coordinator.agentIsRunning`). An agent marked Unknown with no turn isn't
    /// counted: nothing of it is known to be running.
    public func agentIsRunning(_ s: Session) -> Bool {
        s.activeTurn != nil || s.activity == "Running" || s.activity == "Creating" || waitingSessionIDs.contains(s.id)
            || hasBackgroundWork(s) || attention.contains { $0.sessionID == s.id }
    }
    /// The lead and workers of the goal and its subgoals that would keep running if it
    /// were marked done now. Side chats and the goal manager aren't the goal's agents.
    public func agentsRunning(finishing goalID: String) -> [Session] {
        goalCanvasSessions(goalID).filter { !$0.isHistoryOnly && agentIsRunning($0) }
    }
    /// The agent's role in Mark as Done's question: "Lead" or "Worker", and "of <subgoal>"
    /// for a subgoal's agent. The phone gets the same words (`goal.runningAgents`).
    public func runningAgentRole(_ s: Session, finishing goalID: String) -> String {
        let role = s.coordinatorGoalID != nil ? "Lead" : "Worker"
        guard let id = self.goalID(of: s), id != goalID, let subgoal = state.goals?.first(where: { $0.id == id }) else { return role }
        return role + " of " + subgoal.title
    }
    /// What a running agent is doing, in Mark as Done's question.
    public func runningAgentActivity(_ s: Session) -> String {
        if attention.contains(where: { $0.sessionID == s.id }) { return "Waiting for your answer" }
        if s.activeTurn != nil || s.activity == "Running" { return "Working" }
        if let tasks = claudeBackgroundTasks[s.id], !s.archived {
            return tasks.count == 1 ? "Background task: " + tasks[0] : "\(tasks.count) background tasks"
        }
        return "Starting"
    }
}

extension Coordinator {
    func agentIsRunning(_ s: Session) -> Bool { view.agentIsRunning(s) || inFlight.contains(s.id) || switchingModels.contains(s.id) }
    public func agentsRunning(finishing goalID: String) -> [Session] {
        tracking.access(.host)
        return goalCanvasSessions(goalID).filter { !$0.isHistoryOnly && agentIsRunning($0) }
    }
    /// Mark as Done with the user's answer about running agents. `stopAgents` false is
    /// `setGoalStatus(id, status: "done")`. True also stops the agents running at this
    /// moment, which may differ from the ones the question listed: each is interrupted
    /// once it has a turn (a dispatch on its way gets one shortly), and one with only
    /// Claude background tasks is closed by the usual cleanup, which ends them. Returns
    /// the agents being stopped.
    @discardableResult public func markGoalDone(_ id: String, stopAgents: Bool, now: Date = Date()) throws -> [String] {
        try setGoalStatus(id, status: "done", now: now)
        guard stopAgents else { return [] }
        let running = agentsRunning(finishing: id).map(\.id)
        for sid in running where goalAgentStops[sid] == nil { goalAgentStops[sid] = "" }
        cleanupGoalWorkers()
        parkSettledTerminals()
        return running
    }
    /// Interrupts the turn of each agent the user chose to stop, once per turn; runs
    /// with terminal parking (on marking done and each maintenance tick). An agent
    /// leaves the list once it has settled, is archived or its goal is reopened.
    func stopGoalAgents() {
        for (id, interrupted) in goalAgentStops {
            guard let s = state.sessions.first(where: { $0.id == id }), !s.archived, isOnFinishedGoal(s) else { goalAgentStops[id] = nil; continue }
            guard let turn = s.activeTurn else {
                if finishedGoalTerminalIsSettled(s), claudeBackgroundTasks[id] == nil { goalAgentStops[id] = nil }
                continue
            }
            guard turn != interrupted else { continue }
            goalAgentStops[id] = turn
            Task { [weak self] in
                do { try await self?.interrupt(id) }
                catch { self?.errorMessage = "Couldn't stop \(s.title): " + error.localizedDescription }
            }
        }
    }
    /// Claude background tasks keep a finished goal's agent open until they end,
    /// unless the user chose to stop it.
    func backgroundWorkKeepsRunning(_ id: String) -> Bool { claudeBackgroundTasks[id] != nil && goalAgentStops[id] == nil }
    /// The agents being stopped after Stop Them Too, until they settle; for tests and the phone fixture.
    public var agentsBeingStopped: Set<String> { Set(goalAgentStops.keys) }
}
