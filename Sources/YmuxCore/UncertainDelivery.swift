import Foundation

/// When ymux can't tell whether a send reached an agent, it takes it as not delivered (#406). What the
/// send carried stays unread, and the next delivery carries it again, saying that it may repeat
/// something. The agent's own reads and updates are what mark work as seen, and it skips what it has
/// already handled. Nothing waits for proof, and nothing asks the user whether a message arrived.
@MainActor extension Coordinator {
    nonisolated static let disconnectedOutcomeSuffix = " terminal disconnected; refresh to resume and reconcile before dispatch"
    /// How many sends with an unknown outcome one item goes out with: the first and two more. After that
    /// it goes out again only with a delivery something else starts, so an agent that never confirms
    /// doesn't get the same work over and over.
    nonisolated static let uncertainSendLimit = 3
    /// First in what ymux sends an agent after a send whose outcome it couldn't tell.
    nonisolated static let resendNote = "ymux isn't sure its last message reached you, so this may repeat some of it. Skip whatever you've already handled."

    /// A send to `sessionID` that didn't deliver: the goal events and messages it was sending go back to
    /// pending, to go out again. One whose outcome is unknown (`uncertain`) counts as not delivered too:
    /// each item counts the send, and the next send to that session says it may repeat.
    func returnToPending(_ sessionID: String, goals goalIDs: Set<String>, messages: Set<String>, uncertain: Bool) {
        if uncertain { uncertainSessions.insert(sessionID) }
        let add = uncertain ? 1 : 0
        for g in (state.goals ?? []).indices where goalIDs.contains(state.goals![g].id) {
            for j in (state.goals![g].reviewEvents ?? []).indices where state.goals![g].reviewEvents![j].delivery == "sending" {
                state.goals?[g].reviewEvents?[j].delivery = "pending"
                state.goals?[g].reviewEvents?[j].uncertainSends = (state.goals![g].reviewEvents![j].uncertainSends ?? 0) + add
            }
            if state.goals?[g].reviewState == "sending" { state.goals?[g].reviewState = "pending" }
        }
        for u in (state.supervisorUpdates ?? []).indices where messages.contains(state.supervisorUpdates![u].id) {
            state.supervisorUpdates?[u].delivery = "pending"
            state.supervisorUpdates?[u].uncertainSends = (state.supervisorUpdates![u].uncertainSends ?? 0) + add
        }
    }
    /// Holds the next send a little after one whose outcome wasn't known, or a refusal (`noteUpdateNotSent`,
    /// which counts toward the goal's "hasn't been able to send" note; an unknown outcome doesn't).
    func holdNextSend(_ id: String, after error: Error, refused: Bool, now: Date = Date()) {
        if refused { noteUpdateNotSent(id, error: error, now: now); return }
        updateRetry[id] = (updateRetry[id]?.attempts ?? 0, now.addingTimeInterval(10), error.localizedDescription)
    }
    /// A turn whose end ymux never saw, of a process that's gone (killed, crashed, stopped and
    /// restarted): whether the agent handled what it carried is unknown, so it goes out again. The
    /// person's own interruption (Esc) has an end of its own and isn't this.
    func returnLostTurn(_ sessionID: String, turnID: String) {
        let goalIDs = Set((state.goals ?? []).filter { goal in goal.managerID == sessionID && (goal.reviewEvents ?? []).contains { $0.delivery == "delivered" && $0.turnID == turnID } }.map(\.id))
        guard !goalIDs.isEmpty else { return }
        for g in (state.goals ?? []).indices where goalIDs.contains(state.goals![g].id) {
            for j in (state.goals![g].reviewEvents ?? []).indices where state.goals![g].reviewEvents![j].delivery == "delivered" && state.goals![g].reviewEvents![j].turnID == turnID {
                state.goals?[g].reviewEvents?[j].delivery = "sending"; state.goals?[g].reviewEvents?[j].turnID = nil
            }
            if state.goals?[g].reviewState != "sending" { state.goals?[g].reviewState = "sending" }
        }
        returnToPending(sessionID, goals: goalIDs, messages: [], uncertain: true)
    }
    /// At launch, what was being sent when ymux stopped, or what an earlier version left unknown, wasn't
    /// delivered either.
    func recoverUncertainDeliveries() {
        for g in (state.goals ?? []).indices {
            let goal = state.goals![g]
            guard ["sending", "unknown"].contains(goal.reviewState) || (goal.reviewEvents ?? []).contains(where: { ["sending", "unknown"].contains($0.delivery) }) else { continue }
            for j in (goal.reviewEvents ?? []).indices where goal.reviewEvents![j].delivery == "unknown" { state.goals?[g].reviewEvents?[j].delivery = "sending" }
            state.goals?[g].reviewState = "sending"
            returnToPending(goal.managerID, goals: [goal.id], messages: [], uncertain: true)
        }
        for u in (state.supervisorUpdates ?? []).indices where ["sending", "unknown"].contains(state.supervisorUpdates![u].delivery) {
            returnToPending(state.supervisorUpdates![u].managerID, goals: [], messages: [state.supervisorUpdates![u].id], uncertain: true)
        }
    }
    /// `text` as it goes to `id`: after a send whose outcome wasn't known, with `resendNote` first.
    func withResendNote(_ id: String, _ text: String) -> String {
        uncertainSessions.contains(id) ? Self.resendNote + "\n\n" + text : text
    }
    /// Whether a goal's pending update is only what already went out `uncertainSendLimit` times: it
    /// then waits for something new instead of going out again by itself.
    func updateIsSpent(_ goal: Goal) -> Bool {
        let events = (goal.reviewEvents ?? []).filter { $0.delivery == "pending" }
        return !events.isEmpty && events.allSatisfy { ($0.uncertainSends ?? 0) >= Self.uncertainSendLimit }
    }

    /// A terminal agent left Unknown by a send is idle again once its plugin says so and nothing of
    /// ymux's is queued for it (a prompt Claude Code holds, behind a dialog, keeps it busy).
    func recoverConfirmedIdle(_ index: Int, body: Object) {
        let session = state.sessions[index], id = session.id
        guard session.activity == "Unknown", session.activeTurn == nil, body["idle"] as? Bool == true,
              (claudeCommands[id] ?? []).isEmpty, !inFlight.contains(id), !switchingModels.contains(id), !claudeStartingTurns.contains(id) else { return }
        state.sessions[index].activity = "Idle"
        saveUI()
        for goal in goals(for: id) { scheduleGoalWork(goal.id) }
    }

    /// Ends an agent's process and starts it again on the same conversation, as the goal page's Restart
    /// lead and the watchdog do. Whatever is open in its terminal closes.
    public func restartTerminalAgent(_ id: String) async throws {
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider != .codex, !s.archived, !s.isHistoryOnly else { throw YmuxError.message("Choose an active Claude Code, Pi, or Antigravity session") }
        // One that isn't connected has no turn ymux can see, whatever it was doing when it stopped.
        let connected = s.provider == .agy
            ? (agyACPSessions[id]?.connected == true && agyACPSessions[id]?.client.isRunning == true)
            : (claudeReady.contains(id) && Date().timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10)
        guard s.activeTurn == nil || !connected, !inFlight.contains(id), !switchingModels.contains(id) else { throw YmuxError.message("\(s.title) is working; interrupt it before restarting") }
        guard !restartingAgents.contains(id) else { return }
        restartingAgents.insert(id); defer { restartingAgents.remove(id) }
        // A hibernated agent has no process to end: restarting it is waking it (#390). One being
        // hibernated is waited for, then woken or restarted.
        if s.isHibernated || hibernation.stopping[id] != nil {
            beginWork(id); defer { endWork(id) }
            // Its process from an earlier wake didn't connect: that one is ended first (#405).
            endUnconnectedProcess(id); defer { hibernation.superseded.remove(id) }
            if try await wakeIfHibernated(id, for: .user) {
                for goal in goals(for: id) { scheduleGoalWork(goal.id) }
                return
            }
        }
        if s.provider == .agy { closeAgyACP(id, preserveFeed: true) } else { terminals?.stop(id) }
        _ = try await refresh(id)
        for goal in goals(for: id) { scheduleGoalWork(goal.id) }
    }
    /// The goal's lead, restarted (the goal page's Restart lead).
    public func restartGoalLead(_ goalID: String) async throws {
        guard let goal = state.goals?.first(where: { $0.id == goalID }), let lead = goalOwner(goal) else { throw YmuxError.message("This goal has no lead agent") }
        try await restartTerminalAgent(lead.id)
    }
    /// What a goal manager's queued message waits on, for its tool result.
    func goalMessageWait(_ goal: Goal) -> String? {
        guard view.leadNotConnected(goal) else { return nil }
        return "Queued: the lead agent isn't connected to ymux yet. ymux restarts it every few minutes until it connects, then sends this; nobody needs to do anything."
    }
}

extension WorkspaceView {
    /// Whether the goal's lead is a terminal agent that ymux started and that isn't connected, with its
    /// process still there (#405, #406). Nothing ymux sends reaches it until the watchdog's restart, or
    /// the user's Restart lead, connects it.
    public func leadNotConnected(_ goal: Goal) -> Bool {
        guard let lead = goalOwner(goal), lead.provider.terminalHosted, !lead.archived else { return false }
        return claudeNotConnected.contains(lead.id)
    }
    /// Whether what the goal needs is in its lead's terminal: it isn't connected, or it asks the user
    /// something there (trust, login), so the goal page offers its terminal and Restart lead.
    public func leadNeedsTerminal(_ goal: Goal) -> Bool {
        guard let lead = goalOwner(goal), lead.provider.terminalHosted, !lead.archived else { return false }
        return claudeNotConnected.contains(lead.id) || claudeStartProblems[lead.id] != nil
    }
}
