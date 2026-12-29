import Foundation

/// One watchdog for agents ymux can't reach (#406). An agent with work waiting for it (or a turn that
/// its process didn't finish) whose process
/// isn't connected to ymux (no fresh heartbeat) is restarted, as Restart lead does, every
/// `watchdogLimit` of awake time until it connects, with no limit: nobody needs to click anything.
/// Each restart waits for the earlier process to exit, so there's never a second one. Time the
/// computer sleeps, or spends in a maintenance wake (DarkWake), doesn't count. It stops only for what
/// the user has to do by hand, which the goal already says: Claude Code's trust or login question in
/// the terminal, a CLI that isn't installed, a conversation that's gone. The agent's status says
/// it's reconnecting, and how many times ymux has tried.
@MainActor extension Coordinator {
    func watchdogTick() {
        let began = ProcessInfo.processInfo.systemUptime
        defer { perfCounters.record("watchdogTick", since: began) }
        let now = hibernation.clocks().awake
        // Ticks come every few seconds; one that comes late (the app was busy) doesn't count more than that.
        let step = watchdogClock.map { min(max(now - $0, 0), 30) } ?? 0
        watchdogClock = now
        let waiting = watchdogWaiting()
        for id in watchdog.keys where !waiting.contains(id) { watchdog[id] = nil }
        for id in reconnectAttempts.keys where !waiting.contains(id) && !restartingAgents.contains(id) { reconnectAttempts[id] = nil }
        guard systemFullyAwake?() != false else { return }
        for id in waiting {
            let waited = (watchdog[id] ?? 0) + step
            guard waited >= watchdogLimit else { watchdog[id] = waited; continue }
            watchdog[id] = 0
            let attempt = (reconnectAttempts[id] ?? 0) + 1
            reconnectAttempts[id] = attempt
            logHibernation(id, "watchdog: not connected for \(Int(watchdogLimit)) s with work waiting; restarting it (attempt \(attempt))")
            Task { [weak self] in
                do { try await self?.restartTerminalAgent(id) }
                catch { self?.logHibernation(id, "watchdog: restart failed: " + error.localizedDescription) }
            }
        }
    }
    /// The agents with work waiting for them that aren't connected, so that nothing reaches them,
    /// and a restart could help. One pass over the sessions: what doesn't depend on the session
    /// (the goal manager, which agents have a goal review or mail waiting, each provider's
    /// problem) is worked out once, not once per session (#485).
    func watchdogWaiting() -> Set<String> {
        let context = WatchdogContext(self)
        var waiting: Set<String> = []
        for s in state.sessions where watchdogWaits(s, context) { waiting.insert(s.id) }
        return waiting
    }
    /// Whether this one agent is waiting, as `watchdogWaiting` decides it.
    func watchdogWaits(_ s: Session) -> Bool { watchdogWaits(s, WatchdogContext(self)) }

    /// What `watchdogWaits` needs that's the same for every session in one tick.
    @MainActor final class WatchdogContext {
        let now = Date()
        /// Owners of active goals with a review pending.
        let reviewsWaiting: Set<String>
        /// Recipients of messages that start a turn of an idle agent (`pushesToIdleRecipient`).
        let mailWaiting: Set<String>
        private var problems: [AgentProvider: Bool] = [:]
        private unowned let model: Coordinator
        init(_ model: Coordinator) {
            self.model = model
            let view = model.view
            reviewsWaiting = Set((model.state.goals ?? []).lazy.filter { $0.reviewState == "pending" && view.goalIsEffectivelyActive($0) }.compactMap { view.goalOwner($0)?.id })
            mailWaiting = Set((model.state.supervisorUpdates ?? []).lazy.filter { $0.retiredAt == nil && model.pushesToIdleRecipient($0) }.map(\.managerID))
        }
        /// `providerProblem`, asked once per provider (it looks for the CLI on disk).
        func hasProblem(_ provider: AgentProvider) -> Bool {
            if let known = problems[provider] { return known }
            let problem = model.providerProblem(provider) != nil
            problems[provider] = problem
            return problem
        }
    }

    /// Whether the agent has work waiting for it and isn't connected. The cheap tests come first;
    /// every test must hold, so their order doesn't change the answer.
    func watchdogWaits(_ s: Session, _ context: WatchdogContext) -> Bool {
        let id = s.id
        let isConnected = s.provider == .agy
            ? (agyACPSessions[id]?.connected == true && agyACPSessions[id]?.client.isRunning == true)
            : (claudeReady.contains(id) && context.now.timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10)
        guard s.provider != .codex, !s.archived, !s.isHistoryOnly, !s.threadID.isEmpty,
              !isConnected,
              !restartingAgents.contains(id), hibernation.wakes[id] == nil, movingMark(ofSession: id) == nil else { return false }
        // A hibernated agent that wasn't asked to start yet isn't waiting: its wake comes with the work.
        if s.isHibernated, hibernation.failures[id] == nil, !claudeNotConnected.contains(id) { return false }
        // A turn whose process went away mid-way is work too: the restart records how it ended and goes on.
        guard s.activeTurn != nil || context.reviewsWaiting.contains(id) || context.mailWaiting.contains(id) else { return false }
        // A goal manager or quick chat that isn't running isn't started for its mail (#393).
        if (s.isGoalManager || s.isStandalone), (s.provider == .agy ? agyACPSessions[id] == nil : terminals?.isRunning(id) != true) { return false }
        // What only the user can fix; the goal says what to do.
        if agyACPSessions[id]?.failure != nil || context.hasProblem(s.provider) || lostConversationIDs.contains(id) { return false }
        if s.provider.terminalHosted, ClaudeStartDialog.seen(on: terminals?.screenText(id)) != nil { return false }
        return true
    }
}

extension WorkspaceView {
    /// The agent's status while the watchdog restarts it (#406): no action for the user.
    public func reconnectNote(_ s: Session) -> String? {
        reconnectAttempts[s.id].map { "Reconnecting (attempt \($0))" }
    }
}
