import Foundation

@MainActor extension Coordinator {
    /// Resume authorized goal work only after the provider (Codex, or a terminal
    /// extension's turn reports) confirms the previous turn was interrupted and the
    /// same owner is idle. Cached labels alone are insufficient, and an
    /// unbound/lost dispatch remains unresolved.
    func recoverInterruptedGoalOwner(sessionID: String, thread: Object) throws {
        guard let session = state.sessions.first(where: { $0.id == sessionID }),
              session.activity == "Idle", session.activeTurn == nil, !inFlight.contains(sessionID),
              !attention.contains(where: { $0.sessionID == sessionID }),
              string(thread["id"]) == session.threadID, string(object(thread["status"])["type"]) == "idle",
              let turns = thread["turns"] as? [Object], let latest = turns.last,
              string(latest["status"]) == "interrupted", !turns.contains(where: { string($0["status"]) == "inProgress" }),
              let id = session.coordinatorGoalID, let i = state.goals?.firstIndex(where: { $0.id == id }),
              let goal = state.goals?[i], goal.automaticOwner == true, goalIsEffectivelyActive(goal),
              goalWorkState(goal) == .agent, goalOwner(goal)?.id == sessionID else { return }
        let turnID = string(latest["id"])
        guard !turnID.isEmpty, session.reportedTurnID == turnID, goal.recoveredInterruptionTurnID != turnID,
              goal.reviewState != "sending",
              !(state.supervisorUpdates ?? []).contains(where: {
                  $0.goalID == id && $0.managerID == sessionID && $0.delivery == "sending"
              }) else { return }
        let unresolved = (goal.reviewEvents ?? []).filter { ["sending", "delivered"].contains($0.delivery) }
        guard unresolved.allSatisfy({ $0.turnID == turnID }) else { return }
        let before = state.goals
        for j in (state.goals?[i].reviewEvents ?? []).indices where unresolved.contains(where: { $0.id == state.goals![i].reviewEvents![j].id }) {
            state.goals?[i].reviewEvents?[j].delivery = "consumed"
        }
        state.goals?[i].recoveredInterruptionTurnID = turnID
        // This recovery is itself the bounded repair. Its own turn must not
        // rearm another review merely by running or finishing without progress.
        state.goals?[i].repairRequested = true
        if goal.reviewState != "pending" {
            state.goals?[i].reviewState = "none"
            queueGoalReview(id, reason: "The provider confirmed the goal owner's previous turn was interrupted and is now idle. Inspect its conversation and current evidence, then continue this active agent-owned goal within existing authorization.")
        }
        do { try persist("goal.interrupted_owner_recovered") } catch { state.goals = before; throw error }
    }
}
