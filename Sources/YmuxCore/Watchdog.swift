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
        let now = hibernation.clocks().awake
        // Ticks come every few seconds; one that comes late (the app was busy) doesn't count more than that.
        let step = watchdogClock.map { min(max(now - $0, 0), 30) } ?? 0
        watchdogClock = now
        let waiting = Set(state.sessions.filter(watchdogWaits).map(\.id))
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
    /// Whether the agent has work waiting for it and isn't connected, so that nothing reaches it, and
    /// a restart could help.
    func watchdogWaits(_ s: Session) -> Bool {
        let id = s.id
        guard s.provider.terminalHosted, !s.archived, !s.isHistoryOnly, !s.threadID.isEmpty,
              !(claudeReady.contains(id) && Date().timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10),
              !restartingAgents.contains(id), hibernation.wakes[id] == nil, movingMark(ofSession: id) == nil else { return false }
        // A hibernated agent that wasn't asked to start yet isn't waiting: its wake comes with the work.
        if s.isHibernated, hibernation.failures[id] == nil, !claudeNotConnected.contains(id) { return false }
        // A goal manager or quick chat that isn't running isn't started for its mail (#393).
        if (topManager?.id == id || s.isStandalone), terminals?.isRunning(id) != true { return false }
        // What only the user can fix; the goal says what to do.
        if providerProblem(s.provider) != nil || lostConversationIDs.contains(id) { return false }
        if ClaudeStartDialog.seen(on: terminals?.screenText(id)) != nil { return false }
        // A turn whose process went away mid-way is work too: the restart records how it ended and goes on.
        return s.activeTurn != nil
            || (state.goals ?? []).contains { goalOwner($0)?.id == id && $0.reviewState == "pending" && goalIsEffectivelyActive($0) }
            || (state.supervisorUpdates ?? []).contains { $0.managerID == id && $0.retiredAt == nil && pushesToIdleRecipient($0) }
    }
}

extension WorkspaceView {
    /// The agent's status while the watchdog restarts it (#406): no action for the user.
    public func reconnectNote(_ s: Session) -> String? {
        reconnectAttempts[s.id].map { "Reconnecting (attempt \($0))" }
    }
}
