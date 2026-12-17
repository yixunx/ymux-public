import Foundation

public struct HumanActionReply: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var action: String
    public var reply: String
    public var createdAt: Date
    public var acknowledgedAt: Date?
    public init(action: String, reply: String, createdAt: Date = Date()) {
        self.action = action; self.reply = reply; self.createdAt = createdAt
    }
}

@MainActor extension Coordinator {
    public func replyToHumanAction(_ goalID: String, action: String, text: String, now: Date = Date(), requestID: String? = nil) throws {
        try ensureGoalNotMoving(goalID)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 32000 else { throw YmuxError.message("Write a reply of 1–32000 characters") }
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), let goal = state.goals?[i], goal.status != "done",
              let actionIndex = goal.humanActions.firstIndex(of: action) else { throw YmuxError.message("This action changed or the goal is done. Your draft is kept here; review the current goal before replying.") }
        guard goal.automaticOwner == true || state.sessions.contains(where: { $0.id == goal.managerID && $0.manager && !$0.archived }) else { throw YmuxError.message("This goal needs an active manager before you can reply") }
        let before = state
        activateGoalForFeedback(goalID, userFeedbackAt: now)
        let entryID = appendHumanLedgerEntry(goalID, action: action, reply: text, now: now, entryID: requestID)
        state.goals?[i].humanActions.remove(at: actionIndex)
        state.goals?[i].pruneActionChoices()
        appendHumanGoalMessage(goal, action: action, reply: text, entryID: entryID, now: now)
        state.goals?[i].revision += 1; state.goals?[i].updatedAt = now
        queueGoalReview(goalID, reason: "The user replied to a human action. Read the contextual user message in your inbox and decide the next step.")
        do { try persist("goal.human_action_reply") } catch { state = before; throw error }
        if goal.status == "active" { wakeInbox(goal.managerID) }
        if goal.automaticOwner == true { scheduleGoalWork(goalID) }
    }
    /// The user's reply to a request that doesn't come from the reply box: a tap on one of its
    /// fixed answers (#400). It's the same reply as a typed one, and the box keeps its draft.
    public func answerHumanAction(_ goalID: String, action: String, text: String, requestID: String) throws {
        try replyToHumanAction(goalID, action: action, text: text, requestID: requestID)
    }
    /// `event` says what happened, when it's more than a reply.
    func appendHumanGoalMessage(_ goal: Goal, action: String, reply: String?, entryID: String? = nil, event: String? = nil, now: Date) {
        let payload: Object = ["goal_id": goal.id, "goal_title": goal.title, "action": action,
                               "event": event ?? (reply == nil ? "User marked the action complete; decide what comes next" : "User replied; the quoted action was removed from the open list. This is feedback, not a claim that the work was completed. Reconcile it and decide what comes next"),
                               "reply": reply as Any? ?? NSNull()]
        var message = SupervisorUpdate(sourceID: "human", managerID: goal.managerID,
                                       kind: reply == nil ? "Human action completed" : "Human action reply", detail: jsonText(payload))
        message.goalID = goal.id; message.ledgerEntryID = entryID; message.createdAt = now
        if state.supervisorUpdates == nil { state.supervisorUpdates = [] }
        state.supervisorUpdates?.append(message)
    }
}
