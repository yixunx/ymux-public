import Foundation

@MainActor extension Coordinator {
    public func goalAssociatedSessions(_ goal: Goal) -> [Session] { view.goalAssociatedSessions(goal) }
    public func visibleGoals(for managerID: String, status: String = "active", query: String = "") -> [Goal] { view.visibleGoals(for: managerID, status: status, query: query) }
    func readableGoal(_ id: String, managerID: String) throws -> Goal {
        guard let goal = visibleGoals(for: managerID, status: "all").first(where: { $0.id == id }) else { throw YmuxError.message("Choose a goal you own or delegated") }
        return goal
    }
    func sessionsVisibleTo(_ manager: Session) -> [Session] {
        guard let goalID = manager.coordinatorGoalID else { return state.sessions.filter { !$0.isStandalone } }
        return state.sessions.filter { $0.id == manager.id || ($0.goalID == goalID && $0.parentID == manager.id) }
    }
    func validateCoordinatorDispatch(_ session: Session) throws {
        if !session.manager, let goalID = session.goalID, let goal = state.goals?.first(where: { $0.id == goalID }), !goalIsEffectivelyActive(goal) {
            throw YmuxError.message("This goal or an ancestor is paused/done; resume it before dispatch")
        }
        let owner = session.coordinatorGoalID == nil ? state.sessions.first { $0.id == session.parentID && $0.coordinatorGoalID != nil } : session
        guard let owner, let goalID = owner.coordinatorGoalID else { return }
        guard let goal = state.goals?.first(where: { $0.id == goalID }), goalIsEffectivelyActive(goal), goal.managerID == owner.id,
              goal.coordinatorGeneration == owner.coordinatorGeneration, ownerMatchesGoalProject(owner, goal),
              session.id == owner.id || session.goalID == goalID else {
            throw YmuxError.message("This coordinator assignment is stale or its goal is snoozed/done; reconcile before dispatch")
        }
    }
    static let managerOnlyTools: Set<String> = [appActionToolName, "ymux_start_manager", "ymux_assign_manager", "ymux_delegate_goal", "ymux_replace_goal_owner", "ymux_set_goal_parent", "ymux_reorder_goals", "ymux_set_project_archived"]
    func validateCoordinatorTool(_ manager: Session, name: String, args: Object) throws {
        if name == Self.appActionToolName, !manager.isGoalManager || manager.isStandalone { throw YmuxError.message(Self.appActionDenied) }
        // A forward is checked as the tool that would send its text (#442).
        if name == Self.forwardToolName {
            let goal = string(args["goal_id"])
            try validateCoordinatorTool(manager, name: goal.isEmpty ? "ymux_send_message" : "ymux_message_goal", args: goal.isEmpty ? ["session_id": string(args["session_id"])] : ["goal_id": goal])
            return
        }
        guard !manager.isStandalone, !state.sessions.contains(where: { $0.id == string(args["session_id"]) && $0.isStandalone }) else { throw YmuxError.message("Standalone sessions are outside manager coordination") }
        guard let goalID = manager.coordinatorGoalID else { return }
        guard let goal = state.goals?.first(where: { $0.id == goalID }), goal.managerID == manager.id,
              goal.coordinatorGeneration == manager.coordinatorGeneration else { throw YmuxError.message("This goal coordinator assignment has been replaced. End this turn and let the current lead continue.") }
        let readOnly = ["ymux_list_models", "ymux_list_goals", "ymux_read_goal", "ymux_read_goal_ledger", "ymux_list_sessions", "ymux_inspect_session", "ymux_read_changes", "ymux_read_inbox", "ymux_wait_for_updates", "ymux_list_projects", "ymux_list_repository_folders", "ymux_list_project_icons", "ymux_review_diff", "ymux_read_review_comment", "ymux_review_comments_to_post", "ymux_mark_review_comments_posted", "ymux_list_triggers"]
        guard ownerMatchesGoalProject(manager, goal) || ["ymux_read_goal", "ymux_read_goal_ledger", "ymux_inspect_session"].contains(name) else {
            throw YmuxError.message(ownerIsBeingReplaced(manager, goal) ? (goal.ownerReplacementReason != nil ? "ymux is starting a fresh lead for this goal because this conversation has grown large. End this turn now; ymux preserves the goal discussion and reports." : "A manager is replacing you with a new lead. End this turn now; ymux preserves the goal discussion and reports.") : "Primary project changed. End this turn now; ymux will replace you in that project and preserve the goal discussion and reports.")
        }
        let createsSideGoal = name == "ymux_update_goal" && Self.omitsGoalID(args)
        if goalProjectIDs(goal).isEmpty && !readOnly.contains(name) && !["ymux_update_goal", "ymux_create_project", "ymux_reopen_goal"].contains(name) {
            throw YmuxError.message("Choose the goal's primary project with ymux_update_goal before dispatching work.")
        }
        guard goal.status == "active" || readOnly.contains(name) else { throw YmuxError.message("Respect this goal's snoozed/done state. Wait for the user to resume it.") }
        if name == "ymux_create_project", !goalProjectIDs(goal).isEmpty {
            throw YmuxError.message("A goal's lead can't create projects. If the user asked to hand work to a new project, open a side goal: ymux_update_goal without goal_id, with title, detail and new_project: true; its own lead creates the project.")
        }
        guard !Self.managerOnlyTools.contains(name), !Self.scheduledGoalToolNames.contains(name) else { throw YmuxError.message("A goal coordinator cannot change projects, delegate goals, schedule goals or reorganize managers") }
        // Reading another goal changes nothing (#440), and a message to another goal goes to its
        // lead as evidence (#441); reopening a side goal checks its origin separately (#480).
        if ["ymux_update_goal", "ymux_assign_goal", "ymux_reuse_worker", "ymux_start_worker", "ymux_review_diff", "ymux_save_review_guide", "ymux_reorder_reviews", "ymux_delete_reviews", "ymux_review_comments_to_post"].contains(name) {
            guard createsSideGoal || string(args["goal_id"]) == goalID else { throw YmuxError.message("Use only your assigned goal_id") }
        }
        if let target = args["session_id"] as? String {
            if name == "ymux_send_message", target == manager.parentID || view.session(target).map({ $0.manager && $0.parentID == nil && $0.coordinatorGoalID == nil }) == true { return }
            guard let session = sessionsVisibleTo(manager).first(where: { $0.id == target }), target != manager.id || name == "ymux_inspect_session" else {
                let lead = name == "ymux_send_message" ? state.sessions.first(where: { $0.id == target && $0.coordinatorGoalID != nil && $0.coordinatorGoalID != goalID }) : nil
                throw YmuxError.message("Choose a worker belonging to your assigned goal" + (lead.map { "; to reach another goal's lead, use ymux_message_goal with goal_id \($0.coordinatorGoalID!)" } ?? ""))
            }
            if name != "ymux_inspect_session", session.manager { throw YmuxError.message("A goal coordinator controls only its own workers") }
        }
    }
    /// Creation is persisted with a binding before any RPC. An uncertain candidate
    /// is reused/reconciled rather than creating a second coordinator on retry.
    public func delegateGoal(_ id: String, expectedRevision: Int, caller: String = "human", modelChoice: ModelChoice? = nil) async throws -> String {
        guard let goal = state.goals?.first(where: { $0.id == id }), caller == "human" || caller == goal.managerID || caller == goal.originManagerID else { throw YmuxError.message("Choose a goal you own or delegated") }
        if let assigned = state.sessions.first(where: { $0.id == goal.managerID && $0.coordinatorGoalID == id && !$0.archived }) {
            guard assigned.coordinatorGeneration == goal.coordinatorGeneration else { throw YmuxError.message("Coordinator generation needs reconciliation") }
            if ownerMatchesGoalProject(assigned, goal) { return assigned.id }
            try await ensureGoalOwner(id)
            guard let current = state.goals?.first(where: { $0.id == id }), let owner = goalOwner(current) else { throw YmuxError.message("Owner project transfer is waiting for reconciliation") }
            return owner.id
        }
        guard goal.revision == expectedRevision, goalIsEffectivelyActive(goal), goal.reviewState != "sending",
              let owner = state.sessions.first(where: { $0.id == goal.managerID && $0.manager && !$0.archived && $0.coordinatorGoalID == nil }) else { throw YmuxError.message("Read the active goal's current revision and reconcile uncertain reviews before delegation") }
        guard !inFlight.contains(owner.id), owner.activity == "Idle" || caller == owner.id else { throw YmuxError.message("Let the current manager finish or delegate from its own turn") }
        guard !goalWorkers(id).contains(where: { $0.manager || inFlight.contains($0.id) }) else { throw YmuxError.message("Settle in-flight report dispatches; this coordinator pilot supports direct workers only") }
        let generation = (goal.coordinatorGeneration ?? 0) + 1
        let sid: String
        if let candidate = state.sessions.first(where: { $0.coordinatorGoalID == id && $0.coordinatorGeneration == generation && !$0.archived }) {
            guard !candidate.threadID.isEmpty, candidate.activity == "Idle", candidate.activeTurn == nil else { throw YmuxError.message("Existing coordinator setup needs reconciliation; do not create another") }
            sid = candidate.id
        } else {
            guard let projectID = goalExecutionProjectID(goal), let project = projects.first(where: { $0.id == projectID }) else { throw YmuxError.message("Choose an available primary project") }
            sid = try await createSession(projectID: project.id, title: String(("Goal · " + goal.title).prefix(200)), workspace: project.path,
                                          manager: true, readOnly: owner.readOnly, parentID: owner.id, select: false, coordinatorGoalID: id, coordinatorGeneration: generation, modelChoice: modelChoice)
        }
        try activateGoalCoordinator(id, coordinatorID: sid, expectedRevision: expectedRevision)
        return sid
    }
    func activateGoalCoordinator(_ id: String, coordinatorID: String, expectedRevision: Int) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), let candidate = state.sessions.first(where: { $0.id == coordinatorID }),
              let goal = state.goals?[i], goal.revision == expectedRevision, goalIsEffectivelyActive(goal), goal.reviewState != "sending",
              candidate.coordinatorGoalID == id, candidate.coordinatorGeneration == (goal.coordinatorGeneration ?? 0) + 1,
              candidate.parentID == goal.managerID, ownerMatchesGoalProject(candidate, goal), !candidate.archived, candidate.activity == "Idle", !candidate.threadID.isEmpty,
              !goalWorkers(id).contains(where: { $0.manager || inFlight.contains($0.id) }) else { throw YmuxError.message("Goal changed while coordinator setup ran; inspect the goal and existing candidate before retrying") }
        let previous = state
        state.goals?[i].originManagerID = goal.originManagerID ?? goal.managerID
        state.goals?[i].managerID = coordinatorID; state.goals?[i].coordinatorGeneration = candidate.coordinatorGeneration
        state.goals?[i].revision += 1
        let reports = Set(goalWorkers(id).filter { $0.parentID == goal.managerID }.map(\.id))
        for j in state.sessions.indices where reports.contains(state.sessions[j].id) { state.sessions[j].parentID = coordinatorID; state.sessions[j].revision += 1 }
        for j in (state.supervisorUpdates ?? []).indices where state.supervisorUpdates?[j].managerID == goal.managerID && (state.supervisorUpdates?[j].goalID == id || reports.contains(state.supervisorUpdates![j].sourceID)) {
            state.supervisorUpdates?[j].managerID = coordinatorID
        }
        queueGoalReview(id, reason: "Dedicated coordinator assigned; read existing goal and report evidence before continuing authorized work")
        do { try persist("goal.coordinator_assigned") } catch { state = previous; throw error }
        wakeInbox(coordinatorID)
    }
    /// `requestID` becomes the discussion entry's ID (host API idempotency, docs/host-api.md).
    /// `reason`: the goal review's reason for an agent's message; a forward names who forwarded what.
    /// `limit`: larger only for a forward, whose original was checked when it was sent.
    public func sendGoalMessage(_ id: String, text: String, caller: String = "human", requestID: String? = nil, reason: String? = nil, limit agentLimit: Int = agentMessageLimit) throws {
        try ensureGoalNotMoving(id)
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = caller == "human" ? 32000 : agentLimit
        guard !message.isEmpty, message.count <= limit else { throw YmuxError.message("Goal messages must contain 1–\(limit) characters") }
        guard let goal = state.goals?.first(where: { $0.id == id }), goal.status != "done",
              caller == "human" || caller == goal.managerID || caller == goal.originManagerID || view.goalManager(caller) != nil,
              goal.automaticOwner == true || state.sessions.contains(where: { $0.id == goal.managerID && !$0.archived }) else { throw YmuxError.message("Choose an active or snoozed goal you own or delegated") }
        let before = state
        let now = Date()
        activateGoalForFeedback(id, userFeedbackAt: caller == "human" ? now : nil)
        let entryID = caller == "human" ? appendHumanLedgerEntry(id, action: nil, reply: message, now: now, entryID: requestID) : nil
        var update = SupervisorUpdate(sourceID: caller, managerID: goal.managerID, kind: caller == "human" ? "Goal message" : "Goal instruction", detail: message)
        update.goalID = id; update.ledgerEntryID = entryID
        if state.supervisorUpdates == nil { state.supervisorUpdates = [] }
        state.supervisorUpdates?.append(update)
        queueGoalReview(id, reason: caller == "human" ? "User message addressed directly to this goal" : reason ?? "Instruction from this goal's original manager")
        do { try persist("goal.message_queued") } catch { state = before; throw error }
        wakeInbox(goal.managerID)
        if goal.automaticOwner == true { scheduleGoalWork(id) }
    }
    /// Managers with the user's feedback first, then by their oldest pending review; in
    /// `sessions` order otherwise. Each manager's dates come from one pass over the updates
    /// and goals, not one per comparison (#485).
    func reviewManagersInOrder() -> [Session] {
        var human: [String: Date] = [:], review: [String: Date] = [:]
        for update in state.supervisorUpdates ?? [] where update.isUserOrigin {
            human[update.managerID] = min(human[update.managerID] ?? update.createdAt, update.createdAt)
        }
        for goal in state.goals ?? [] where goal.status == "active" && goal.reviewState == "pending" {
            let oldest = (goal.reviewEvents ?? []).filter { $0.delivery == "pending" }.map(\.createdAt).reduce(goal.updatedAt, min)
            review[goal.managerID] = min(review[goal.managerID] ?? oldest, oldest)
        }
        return state.sessions.filter { $0.manager && !$0.archived }.enumerated().map { position, session in
            let first = human[session.id]
            return (rank: first == nil ? 1 : 0, date: first ?? review[session.id] ?? .distantFuture, position: position, session: session)
        }.sorted { ($0.rank, $0.date, $0.position) < ($1.rank, $1.date, $1.position) }.map(\.session)
    }
    func bindGoalReviewEvents(_ id: String, through generation: Int, turnID: String?, outcome: String) {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }) else { return }
        // A short turn can finish before the send returns, and nothing reports it again.
        let session = state.sessions.first { $0.id == state.goals![i].managerID }
        let finished = outcome == "delivered" && turnID != nil && session?.activeTurn != turnID && session?.reportedTurnID == turnID
        for j in (state.goals?[i].reviewEvents ?? []).indices where state.goals![i].reviewEvents![j].generation <= generation && state.goals![i].reviewEvents![j].delivery == "sending" {
            state.goals?[i].reviewEvents?[j].delivery = finished ? "consumed" : outcome; state.goals?[i].reviewEvents?[j].turnID = turnID
        }
    }
    /// Whether a failed send can't have reached the agent: it was refused, or it
    /// failed before ymux recorded a request. A Claude CLI that exited stays
    /// uncertain, so ymux doesn't keep launching one that can't start.
    func nothingDelivered(_ error: Error, to id: String, lastReceipt: String?) -> Bool {
        if let error = error as? ClaudeNotConnected, error.exited { return false }
        return error is NothingDelivered || state.receipts.last(where: { $0.sessionID == id })?.id == lastReceipt
    }
    /// Holds further attempts for a moment. A Claude that hasn't connected isn't held:
    /// its next attempt waits for the connection, so it continues as soon as it connects.
    func noteUpdateNotSent(_ id: String, error: Error, now: Date = Date()) {
        if error is ClaudeNotConnected { return }
        let attempts = (updateRetry[id]?.attempts ?? 0) + 1
        updateRetry[id] = (attempts, now.addingTimeInterval(min(30, pow(2, Double(attempts)))), error.localizedDescription)
    }
    func updateIsHeld(_ id: String, now: Date = Date()) -> Bool {
        guard let retry = updateRetry[id], now < retry.next else { return false }
        return true
    }
    /// A lead can consume a review itself before a refused send is retried.
    /// Backoff belongs to the manager and may still cover a different goal.
    func clearSettledUpdateRetry(_ managerID: String) {
        guard updateRetry[managerID] != nil,
              !(state.goals ?? []).contains(where: { $0.managerID == managerID && view.hasUnsentUpdate($0) }) else { return }
        updateRetry[managerID] = nil
    }
    public func updateNotSentNote(_ goal: Goal) -> String? { view.updateNotSentNote(goal) }
    func recordCoordinatorResult(sessionID: String, turnID: String, status: String = "completed", output: String) {
        if reviewFeedbackRefusedTurn[sessionID] == turnID { reviewFeedbackRefusedTurn[sessionID] = nil }
        guard let session = state.sessions.first(where: { $0.id == sessionID }), let id = session.coordinatorGoalID,
              let i = state.goals?.firstIndex(where: { $0.id == id && $0.managerID == sessionID && $0.coordinatorGeneration == session.coordinatorGeneration }) else { return }
        state.goals?[i].coordinatorResult = String(output.suffix(8000)); state.goals?[i].coordinatorResultAt = Date()
        // A turn that started has its update, however it ended (#238). An interrupted
        // or failed turn doesn't start another by itself: the user stopped it, restart
        // recovery continues it, or the goal shows the failure. The exception is a turn
        // ymux stopped to steer, whose next turn is already on its way and keeps the
        // one repair request. An update still being sent isn't this turn's; the send's
        // own result settles it.
        for j in (state.goals?[i].reviewEvents ?? []).indices {
            let event = state.goals![i].reviewEvents![j]
            guard event.delivery == "delivered", event.turnID == turnID else { continue }
            state.goals?[i].reviewEvents?[j].delivery = "consumed"
            if status != "completed", !sendingReviewsTo.contains(sessionID) { state.goals?[i].repairRequested = true }
        }
    }
}

extension WorkspaceView {
    public func goalAssociatedSessions(_ goal: Goal) -> [Session] {
        goalWorkers(goal.id) + (goalHierarchyIndex.coordinators[goal.id] ?? []).filter { $0.id == goal.managerID }
    }
    public func visibleGoals(for managerID: String, status: String = "active", query: String = "") -> [Goal] {
        (state.goals ?? []).filter {
            (goalManager(managerID) != nil || $0.managerID == managerID || $0.originManagerID == managerID) && (status == "all" || $0.status == status) &&
            (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query))
        }.sorted { $0.id < $1.id }
    }
}

extension WorkspaceView {
    /// A steer or a follow-up prompt can still carry feedback when a
    /// previous delivery has already settled the review itself.
    func hasUnsentUpdate(_ goal: Goal) -> Bool {
        guard goal.status == "active" else { return false }
        if goal.reviewState == "pending" || goal.reviewState == "sending" { return true }
        return (state.supervisorUpdates ?? []).contains {
            $0.managerID == goal.managerID && $0.goalID == goal.id && $0.retiredAt == nil &&
                ($0.delivery == "pending" || $0.delivery == "sending") && ($0.isHumanFeedback || Coordinator.isInlineReview($0))
        }
    }

    /// Says why updates aren't reaching the lead, once it's more than a brief refusal.
    public func updateNotSentNote(_ goal: Goal) -> String? {
        guard let retry = updateRetry[goal.managerID], retry.attempts >= 3, hasUnsentUpdate(goal) else { return nil }
        return "ymux hasn't been able to send the lead agent its latest update, and keeps trying. Last response: " + retry.reason
    }
}
