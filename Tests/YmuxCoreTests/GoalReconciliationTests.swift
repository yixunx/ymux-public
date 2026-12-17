import XCTest
@testable import YmuxCore

final class GoalReconciliationTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-reconciliation-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"
        var goal = Goal(managerID: owner.id, title: "Work")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        c.state.sessions = [owner]; c.state.goals = [goal]
        return (c, root, goal.id, owner.id)
    }

    @MainActor private func dueCheck(_ c: Coordinator, now: Date, background: Bool = false) {
        c.state.goals?[0].workState = "external"
        c.state.goals?[0].background = background ? true : nil
        c.state.goals?[0].checks = [GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-10))]
    }

    @MainActor private func startCheckAsk(_ c: Coordinator, now: Date) async throws -> String {
        try c.reconcileGoals(now: now)
        XCTAssertEqual(c.state.goals?[0].reviewState, "pending")
        try await c.deliverGoalReviews()
        return try XCTUnwrap(c.state.sessions[0].activeTurn)
    }

    @MainActor private func finishTurn(_ c: Coordinator, _ id: String, status: String, afterSomeOutput: Bool = false) {
        var turn: Object = ["id": id, "status": status]
        if afterSomeOutput {
            turn["items"] = [["type": "agentMessage", "text": "I started the check."]]
            turn["error"] = ["message": "Connection refused"]
        }
        c.client.onNotification?("turn/completed", ["threadId": "owner-thread", "turn": turn])
    }

    @MainActor func testEvidenceFromBeforeUserReplyQueuesOneMissingNextStepReview() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let done = try c.updateGoal(managerID: owner, args: [
            "goal_id": id, "expected_revision": c.state.goals![0].revision,
            "completion_evidence": "Previous result verified", "work_state": "human", "human_actions": ["Review the result"],
        ], now: now.addingTimeInterval(-60))
        try c.replyToHumanAction(id, action: "Review the result", text: "Please do another pass.", now: now)
        try c.acknowledgeInbox(owner, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        let current = try c.updateGoal(managerID: owner, args: [
            "goal_id": id, "expected_revision": c.state.goals![0].revision,
        ], now: now.addingTimeInterval(1))
        XCTAssertNil(current.parentGoalID)
        XCTAssertEqual(c.goalWorkState(current), .agent)
        XCTAssertEqual(current.lastUserFeedbackAt, now)
        XCTAssertEqual(current.completionEvidence, done.completionEvidence)
        XCTAssertEqual(current.completionEvidenceAt, done.completionEvidenceAt)
        XCTAssertEqual(c.goalAttentionKind(current), .nextStepMissing)

        let generation = current.reviewGeneration
        for _ in 0..<3 { try c.reconcileGoals(now: now.addingTimeInterval(2)) }
        let queued = try XCTUnwrap(c.state.goals?.first)
        XCTAssertEqual(queued.reviewGeneration, generation + 1)
        XCTAssertEqual(queued.reviewEvents?.filter { $0.reason == "No active work or next step is recorded" }.count, 1)
        XCTAssertEqual(queued.reviewState, "pending")
        XCTAssertTrue(queued.repairRequested)

        // The repair settled without a next step: the hint returns and the review does not repeat.
        c.state.goals?[0].reviewState = "none"
        try c.reconcileGoals(now: now.addingTimeInterval(3))
        XCTAssertEqual(c.state.goals?[0].reviewGeneration, generation + 1)
        XCTAssertEqual(c.goalAttentionKind(c.state.goals![0]), .nextStepMissing)
    }

    @MainActor func testEvidenceRecordedAfterUserReplyStillCoversNextStep() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        c.state.goals?[0].workState = "human"; c.state.goals?[0].humanActions = ["Review the result"]
        c.state.goals?[0].completionEvidence = "Test passed"
        try c.replyToHumanAction(id, action: "Review the result", text: "Run it again.", now: now)
        try c.acknowledgeInbox(owner, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        let fresh = try c.updateGoal(managerID: owner, args: [
            "goal_id": id, "expected_revision": c.state.goals![0].revision, "completion_evidence": "Test passed",
        ], now: now.addingTimeInterval(1))
        XCTAssertEqual(fresh.completionEvidenceAt, now.addingTimeInterval(1), "Re-recording identical evidence is a new result")
        XCTAssertNil(c.goalAttentionKind(fresh))
        try c.reconcileGoals(now: now.addingTimeInterval(2))
        XCTAssertEqual(c.state.goals?[0].reviewGeneration, fresh.reviewGeneration)
        XCTAssertFalse(c.state.goals![0].repairRequested)
        let next = try JSONDecoder().decode(Goal.self, from: JSONEncoder().encode(fresh))
        XCTAssertEqual(next.lastUserFeedbackAt, now)
        XCTAssertEqual(next.completionEvidenceAt, fresh.completionEvidenceAt)
    }

    @MainActor func testLegacyEvidenceUsesHistoricalFeedbackAcrossRemoteProjection() throws {
        let (c, root, _, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var goal = c.state.goals![0]
        goal.completionEvidence = "Earlier result"
        XCTAssertNil(c.goalAttentionKind(goal))
        goal.ledgerEntries = [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Follow up")]
        XCTAssertEqual(c.goalAttentionKind(goal), .nextStepMissing)

        // The Mac can render a remote goal without loading the reply from its discussion.
        let wire = HostWorkspaceMapping.goal(goal)
        let received = try JSONDecoder().decode(type(of: wire), from: JSONEncoder().encode(wire))
        let remote = HostWorkspaceMapping.goal(received, entries: [])
        XCTAssertEqual(remote.completionEvidence, goal.completionEvidence)
        XCTAssertEqual(remote.lastUserFeedbackAt, goal.ledgerEntries?.last?.createdAt)
        XCTAssertEqual(c.goalAttentionKind(remote), .nextStepMissing)
        goal.completionEvidenceAt = goal.recordedUserFeedbackAt?.addingTimeInterval(1)
        let refreshed = HostWorkspaceMapping.goal(HostWorkspaceMapping.goal(goal), entries: [])
        XCTAssertNil(c.goalAttentionKind(refreshed))
    }

    @MainActor func testRepairReviewCannotRearmItselfByRunning() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.reconcileGoals()
        XCTAssertTrue(c.state.goals![0].repairRequested)
        let generation = c.state.goals![0].reviewGeneration
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "repair"
        c.state.goals?[0].reviewState = "none"
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "work_state": "agent"])
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertTrue(c.state.goals![0].repairRequested, "A review's own turn is not a repaired next step")
        c.client.onNotification?("turn/completed", ["threadId": "owner-thread", "turn": ["id": "repair", "status": "completed"]])
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        XCTAssertEqual(c.goalAttentionKind(c.state.goals![0]), .nextStepMissing)
    }

    @MainActor func testPendingOrUncertainReviewDoesNotAccumulateRepairEvents() throws {
        let (c, root, id, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.queueGoalReview(id, reason: "New authorized work")
        let generation = c.state.goals![0].reviewGeneration
        for delivery in ["pending", "sending", "unknown"] {
            c.state.goals?[0].reviewState = delivery
            try c.reconcileGoals()
            XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
            XCTAssertFalse(c.state.goals![0].repairRequested)
            XCTAssertEqual(c.state.goals![0].reviewState, delivery)
        }
    }

    @MainActor func testRealNextStepRearmsOneRepairAndWorkerCompletionStillQueuesEvidence() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.reconcileGoals(); c.state.goals?[0].reviewState = "none"
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: root.path)
        worker.threadID = "worker-thread"; worker.parentID = owner; worker.goalID = id
        worker.activity = "Running"; worker.activeTurn = "work"
        c.state.sessions.append(worker)
        try c.reconcileGoals(); XCTAssertFalse(c.state.goals![0].repairRequested)
        let generation = c.state.goals![0].reviewGeneration
        for _ in 0..<10 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": ["id": "work", "status": "completed", "items": [["type": "agentMessage", "text": "Evidence"]]]])
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        try c.reconcileGoals()
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1, "Completion review already covers the next-step decision")
        c.state.goals?[0].reviewState = "none"
        try c.reconcileGoals()
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 2)
        for _ in 0..<10 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 2)
    }

    @MainActor private func missingNextStepReviews(_ c: Coordinator) -> Int {
        (c.state.goals![0].reviewEvents ?? []).filter { $0.reason == "No active work or next step is recorded" }.count
    }

    /// A worker's turn stands still at a dialog in its terminal until the user answers there. The
    /// lead hears of the dialog once; nothing is missing from the plan while it's open.
    @MainActor func testAWorkerWaitingForAnAnswerInItsTerminalIsANextStep() async throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: root.path)
        worker.modelChoice = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "medium")
        worker.threadID = "worker-thread"; worker.parentID = owner; worker.goalID = id
        worker.activity = "Running"; worker.activeTurn = "work"
        c.state.sessions.append(worker)
        c.claudePlugins[worker.id] = root.appendingPathComponent("binding")
        for (tool, title) in [("Bash", "Approval needed"), ("AskUserQuestion", "Question"), ("Claude Code dialog", "Input needed")] {
            let generation = c.state.goals![0].reviewGeneration
            _ = try await c.terminalCLIRequest(worker.id, operation: "attention", body: ["binding": "binding", "tool": tool, "title": title])
            XCTAssertEqual(c.state.goals![0].reviewReason, "An associated session needs human input")
            // The lead has read that, and its turn is over.
            c.state.goals?[0].reviewState = "none"
            for _ in 0..<5 { try c.reconcileGoals() }
            XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1, title)
            XCTAssertEqual(c.state.goals![0].reviewState, "none", title)
            _ = try await c.terminalCLIRequest(worker.id, operation: "attention-resolved", body: ["binding": "binding", "tool": tool])
            for _ in 0..<5 { try c.reconcileGoals() }
        }
        XCTAssertEqual(missingNextStepReviews(c), 0)
        // The worker is done and the plan says nothing more: now something is missing, once.
        let i = c.state.sessions.firstIndex { $0.id == worker.id }!
        c.state.sessions[i].activity = "Idle"; c.state.sessions[i].activeTurn = nil
        for _ in 0..<5 { try c.reconcileGoals(); c.state.goals?[0].reviewState = "none" }
        XCTAssertEqual(missingNextStepReviews(c), 1)
    }

    /// The lead's own dialog holds its turn open, as its running turn does: no reminder, and the one
    /// it had doesn't come back because the repair turn itself had to ask.
    @MainActor func testALeadWaitingForAnAnswerIsNotRemindedAndKeepsItsOneReminder() throws {
        let (c, root, _, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        func ask() { c.attention = [Attention(id: "ask", wireID: "ask", method: "claude/requestApproval", params: ["tool": "Bash"], sessionID: owner, generation: 0)] }
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "turn"; ask()
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertEqual(missingNextStepReviews(c), 0)
        XCTAssertFalse(c.state.goals![0].repairRequested)

        c.attention = []; c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        try c.reconcileGoals()
        XCTAssertEqual(missingNextStepReviews(c), 1)
        c.state.goals?[0].reviewState = "none"
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "repair"; ask()
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertTrue(c.state.goals![0].repairRequested, "Asking the user something isn't a recorded next step")
        c.attention = []; c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertEqual(missingNextStepReviews(c), 1)
    }

    /// A request whose turn is no longer open waits for nobody, so it can't stand in for a next step.
    @MainActor func testALeftoverRequestIsNotANextStep() throws {
        for (activity, turn, archived) in [("Idle", nil, false), ("Unknown", "lost", false), ("Running", nil, false), ("Running", "work", true)] as [(String, String?, Bool)] {
            let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
            var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: root.path)
            worker.parentID = owner; worker.goalID = id; worker.activity = activity; worker.activeTurn = turn; worker.archived = archived
            c.state.sessions.append(worker)
            c.attention = [Attention(id: "old", wireID: "old", method: "item/tool/requestUserInput", params: [:], sessionID: worker.id, generation: 0)]
            for _ in 0..<5 { try c.reconcileGoals(); c.state.goals?[0].reviewState = "none" }
            XCTAssertEqual(missingNextStepReviews(c), 1, "\(activity), turn \(turn ?? "none"), archived \(archived)")
        }
    }

    @MainActor func testQuietBookkeepingPreservesLedgerButMeaningfulReplyAndCompletionAppear() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.ensureGoalLedger(id)
        let entries = c.goalLedger(id)
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "work_state": "agent"])
        XCTAssertEqual(c.goalLedger(id), entries)
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Verified the requested result.", "completion_evidence": "Result verified", "work_state": "human", "human_actions": ["Review the result and mark done or reply"]])
        XCTAssertEqual(c.goalLedger(id).count, entries.count + 1)
        XCTAssertEqual(c.goalLedger(id).last?.body, "Verified the requested result.")
        XCTAssertEqual(c.state.goals![0].status, "active")
        XCTAssertEqual(c.goalWorkState(c.state.goals![0]), .human)
    }
    /// The user may not answer for a long time, and a worker's result can change what
    /// the lead should ask them, so it wakes the lead. The request stands until the
    /// lead changes it, and the lead's own turn doesn't wake it again.
    @MainActor func testWorkerEvidenceWakesALeadWaitingOnTheUser() async throws {
        let (c, root, id, owner) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.goals?[0].workState = "human"; c.state.goals?[0].humanActions = ["Review the result"]
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: root.path)
        worker.threadID = "worker-thread"; worker.parentID = owner; worker.goalID = id
        c.state.sessions.append(worker)
        let generation = c.state.goals![0].reviewGeneration
        c.recordCompletion(sessionID: worker.id, turn: ["id": "worker-finished", "status": "completed", "items": [["type": "agentMessage", "text": "Retain this evidence"]]])
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.count, 1)
        XCTAssertEqual(c.goalWorkState(c.state.goals![0]), .human, "The request to the user stands")
        XCTAssertEqual(c.state.goals![0].humanActions, ["Review the result"])
        XCTAssertEqual(c.state.supervisorUpdates?.first?.detail, "Retain this evidence")

        // The lead looks and changes nothing: its update and its finished turn don't wake it again.
        let index = c.state.sessions.firstIndex { $0.id == owner }!
        c.recordCompletion(sessionID: owner, turn: ["id": string(c.state.sessions[index].activeTurn), "status": "completed", "items": []])
        let settled = c.state.goals![0].reviewGeneration
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision], automaticOwner: true)
        c.state.sessions[c.state.sessions.firstIndex { $0.id == owner }!].activity = "Idle"
        c.state.sessions[c.state.sessions.firstIndex { $0.id == owner }!].activeTurn = nil
        for _ in 0..<5 { try c.reconcileGoals(); try await c.deliverGoalReviews() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, settled)
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.count, 1)
    }

    /// A subgoal's evidence reaches a parent waiting on the user; other events don't.
    @MainActor func testHumanParentWaitWakesOnlyForEvidence() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals?[0].workState = "human"; c.state.goals?[0].humanActions = ["Choose the next task"]
        var child = Goal(managerID: owner, title: "Child"); child.parentGoalID = id
        c.state.goals?.append(child)
        let generation = c.state.goals![0].reviewGeneration
        c.queueGoalReview(child.id, reason: "Child resumed")
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        c.queueGoalReview(child.id, reason: "New child evidence", evidence: true)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        c.state.goals?[0].reviewState = "none"
        let woken = c.state.goals![0].reviewGeneration
        // Even an incomplete historical wait must remain quiet instead of polling.
        c.state.goals?.removeLast(); c.state.goals?[0].humanActions = []
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, woken)
        XCTAssertFalse(c.state.goals![0].repairRequested)
    }

    @MainActor func testAutomaticChecksWakeAWaitingLeadWithIdleWork() throws {
        let (c, root, _, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        c.state.goals?[0].checks = [GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-10))]
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "ongoing"
        for workState in ["agent", "external", "human"] {
            c.state.goals?[0].workState = workState
            try c.reconcileGoals(now: now)
            XCTAssertNil(c.state.goals![0].checks[0].requestedAt)
            XCTAssertEqual(c.state.goals![0].reviewGeneration, 0)
        }
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        c.state.goals?[0].workState = "agent"
        try c.reconcileGoals(now: now)
        XCTAssertNil(c.state.goals![0].checks[0].requestedAt)
        // Waiting on the user doesn't hold a check that's due; it can change what to ask them.
        c.state.goals?[0].workState = "human"
        try c.reconcileGoals(now: now)
        XCTAssertEqual(c.state.goals![0].checks[0].requestedAt, now)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 1)
        for _ in 0..<5 { try c.reconcileGoals(now: now.addingTimeInterval(600)) }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 1)
    }

    @MainActor func testAnUnansweredCheckIsAskedAgainThenLeftToTheUser() async throws {
        let (c, root, _, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let start = Date()
        dueCheck(c, now: start)
        let goal = { c.state.goals![0] }

        let first = try await startCheckAsk(c, now: start)
        XCTAssertEqual(goal().reviewGeneration, 1); XCTAssertEqual(goal().reviewReason, "An external condition is due for checking")
        XCTAssertEqual(goal().checks[0].timesAsked, 0, "An outstanding ask has not used the budget")
        finishTurn(c, first, status: "completed")

        // Too soon, or while the lead is busy: no new request and no overdue warning.
        try c.reconcileGoals(now: start.addingTimeInterval(GoalCheck.askAgainAfter - 1))
        XCTAssertEqual(goal().reviewGeneration, 1)
        XCTAssertNil(c.goalAttentionKind(goal(), now: start.addingTimeInterval(GoalCheck.askAgainAfter - 1)))
        c.state.sessions[0].activity = "Unknown"
        try c.reconcileGoals(now: start.addingTimeInterval(GoalCheck.askAgainAfter))
        XCTAssertEqual(goal().reviewGeneration, 1, "A lead that hasn't come back yet can't be asked")
        c.state.sessions[0].activity = "Idle"

        var now = start.addingTimeInterval(9 * 3600)
        try c.reconcileGoals(now: now)
        XCTAssertEqual(goal().reviewGeneration, 2); XCTAssertEqual(goal().checks[0].requestedAt, now); XCTAssertEqual(goal().checks[0].timesAsked, 1)
        XCTAssertTrue(goal().reviewReason.contains("still overdue") && goal().reviewReason.contains("external_checks"), goal().reviewReason)
        // An update still on its way isn't repeated.
        now.addTimeInterval(GoalCheck.askAgainAfter)
        try c.reconcileGoals(now: now)
        XCTAssertEqual(goal().reviewGeneration, 2)
        try await c.deliverGoalReviews()
        finishTurn(c, try XCTUnwrap(c.state.sessions[0].activeTurn), status: "completed")
        XCTAssertNil(c.goalAttentionKind(goal(), now: now))

        let third = try await startCheckAsk(c, now: now)
        XCTAssertEqual(goal().checks[0].timesAsked, 2)
        finishTurn(c, third, status: "completed")
        XCTAssertEqual(goal().checks[0].timesAsked, 3)
        XCTAssertEqual(c.goalAttentionKind(goal(), now: now), .checkNeedsUpdate)
        XCTAssertTrue(c.attentionNote(goal())?.contains("hasn't recorded a result or a new time") == true)
        let generation = goal().reviewGeneration
        for hours in 1...5 { try c.reconcileGoals(now: now.addingTimeInterval(Double(hours) * 3600)) }
        XCTAssertEqual(goal().reviewGeneration, generation)
    }

    @MainActor func testCheckAsksWithoutAnAcceptedTurnIDUseTheAskBudget() async throws {
        for replyID in ["", "earlier-failure"] {
            let (c, root, _, owner) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
            let peer = try WebSocketFixture(turnReplyID: replyID)
            defer { withExtendedLifetime(peer) {} }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            var now = Date()
            dueCheck(c, now: now)
            finishTurn(c, "earlier-failure", status: "failed")
            let goal = { c.state.goals![0] }

            for attempt in 1...3 {
                try c.reconcileGoals(now: now)
                try await c.deliverGoalReviews()
                XCTAssertEqual(goal().reviewGeneration, attempt)
                XCTAssertEqual(goal().checks[0].timesAsked, attempt - 1)
                guard case .queued = goal().checks[0].pendingAsk else { return XCTFail("The reply cannot bind this ask") }
                XCTAssertNil(c.state.sessions[0].activeTurn)
                XCTAssertEqual(c.state.sessions[0].activity, replyID.isEmpty ? "Unknown" : "Idle")
                c.reconcileObservedThread(["status": ["type": "idle"]], sessionID: owner)
                now.addTimeInterval(GoalCheck.askAgainAfter)
                try c.reconcileGoals(now: now)
                XCTAssertEqual(goal().checks[0].timesAsked, attempt)
                XCTAssertNil(goal().checks[0].consecutiveAskFailures, "Neither missing nor stale IDs establish a failed check turn")
            }
            XCTAssertNil(goal().checks[0].pendingAsk)
            XCTAssertEqual(c.goalAttentionKind(goal(), now: now), .checkNeedsUpdate)
            try c.reconcileGoals(now: now.addingTimeInterval(3600))
            XCTAssertEqual(goal().reviewGeneration, 3)
        }
    }

    @MainActor func testCheckAsksWithNoCompletionEventUseTheAskBudgetAndPreserveBackoff() async throws {
        let (c, root, _, owner) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var now = Date()
        dueCheck(c, now: now)
        let goal = { c.state.goals![0] }
        for _ in 1...2 {
            let turn = try await startCheckAsk(c, now: now)
            finishTurn(c, turn, status: "failed")
            now = try XCTUnwrap(goal().checks[0].nextAskAt)
        }
        let failedAt = try XCTUnwrap(goal().checks[0].lastAskFailureAt)
        for attempt in 1...3 {
            let turn = try await startCheckAsk(c, now: now)
            guard case .started(_, let boundTurn) = goal().checks[0].pendingAsk else { return XCTFail("Expected a bound ask") }
            XCTAssertEqual(boundTurn, turn)
            XCTAssertEqual(goal().checks[0].timesAsked, attempt - 1)
            now.addTimeInterval(GoalCheck.askAgainAfter)
            try c.reconcileGoals(now: now)
            XCTAssertEqual(goal().checks[0].timesAsked, attempt - 1, "A still-running turn stays unsettled")
            // The provider confirms idle after reconnect, with no result for this turn.
            c.reconcileObservedThread(["status": ["type": "idle"]], sessionID: owner)
            try c.reconcileGoals(now: now.addingTimeInterval(-1))
            XCTAssertEqual(goal().checks[0].timesAsked, attempt - 1)
            try c.reconcileGoals(now: now)
            XCTAssertEqual(goal().checks[0].timesAsked, attempt)
            XCTAssertEqual(goal().checks[0].consecutiveAskFailures, 2)
            XCTAssertEqual(goal().checks[0].lastAskFailureAt, failedAt)
        }
        XCTAssertNil(goal().checks[0].pendingAsk)
        XCTAssertEqual(c.goalAttentionKind(goal(), now: now), .checkNeedsUpdate)
        for hour in 1...3 { try c.reconcileGoals(now: now.addingTimeInterval(Double(hour) * 3600)) }
        XCTAssertEqual(goal().reviewGeneration, 5, "Two known failures and three unconfirmed turns")
        XCTAssertTrue(goal().reviewEvents?.allSatisfy { $0.delivery == "consumed" } == true)
    }

    @MainActor func testInterruptedCheckAskUsesTheAskBudget() async throws {
        let (c, root, _, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let now = Date()
        dueCheck(c, now: now)
        let turn = try await startCheckAsk(c, now: now)
        finishTurn(c, turn, status: "interrupted")
        XCTAssertEqual(c.state.goals?[0].checks[0].timesAsked, 1)
        XCTAssertNil(c.state.goals?[0].checks[0].pendingAsk)
        XCTAssertNil(c.state.goals?[0].checks[0].consecutiveAskFailures)
    }

    @MainActor func testFailedCheckAsksKeepRetryingAndKeepFailureVisibleUntilSuccess() async throws {
        let (c, root, _, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var now = Date()
        dueCheck(c, now: now, background: true)
        let goal = { c.state.goals![0] }
        func assertFailureVisible() {
            XCTAssertTrue(c.leadTurnFailure(goal())?.hasPrefix("The lead agent's last turn failed") == true)
            XCTAssertNotEqual(c.goalAttentionKind(goal(), now: now), .checkNeedsUpdate)
            c.reconcileBackgroundGoals()
            XCTAssertEqual(goal().backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
        }
        // While the lead runs the retry, the warning is gone (#412).
        func assertFailureHidden() {
            XCTAssertNil(c.leadTurnFailure(goal()))
            c.reconcileBackgroundGoals()
            XCTAssertNil(goal().backgroundProblems)
        }

        for attempt in 1...10 {
            let turn = try await startCheckAsk(c, now: now)
            if attempt > 1 { assertFailureHidden() }
            finishTurn(c, turn, status: "failed", afterSomeOutput: attempt == 1)
            XCTAssertTrue(c.state.sessions[0].lastOutcome.hasPrefix("failed"))
            XCTAssertEqual(goal().checks[0].timesAsked, 0)
            XCTAssertEqual(goal().checks[0].consecutiveAskFailures, attempt)
            assertFailureVisible()
            now = try XCTUnwrap(goal().checks[0].nextAskAt)
        }
        XCTAssertEqual(goal().reviewGeneration, 10)
        try c.reconcileGoals(now: now)
        assertFailureVisible()
        try await c.deliverGoalReviews()
        assertFailureHidden()
        finishTurn(c, try XCTUnwrap(c.state.sessions[0].activeTurn), status: "completed")
        XCTAssertNil(c.leadTurnFailure(goal()))
        c.reconcileBackgroundGoals()
        XCTAssertNil(goal().backgroundProblems)
        XCTAssertEqual(goal().checks[0].timesAsked, 1)
        XCTAssertEqual(goal().ledgerEntries?.filter { $0.kind == BackgroundProblem.entryKind }.count, 1)
    }

    @MainActor func testFailedCheckAsksStillAllowThreeCompletedUnansweredTurns() async throws {
        let (c, root, _, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: ["failed", "failed"])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var now = Date()
        dueCheck(c, now: now)
        let goal = { c.state.goals![0] }
        for failed in 1...2 {
            try c.reconcileGoals(now: now)
            try await c.deliverGoalReviews()
            XCTAssertNil(c.state.sessions[0].activeTurn, "The provider finished before acknowledging the ask")
            XCTAssertEqual(goal().checks[0].consecutiveAskFailures, failed)
            XCTAssertEqual(goal().checks[0].timesAsked, 0)
            now = try XCTUnwrap(goal().checks[0].nextAskAt)
        }
        for completed in 1...3 {
            let turn = try await startCheckAsk(c, now: now)
            finishTurn(c, turn, status: "completed")
            XCTAssertEqual(goal().checks[0].timesAsked, completed)
            XCTAssertEqual(c.goalAttentionKind(goal(), now: now), completed == 3 ? .checkNeedsUpdate : nil)
            now = try XCTUnwrap(goal().checks[0].nextAskAt)
        }
        try c.reconcileGoals(now: now.addingTimeInterval(3600))
        XCTAssertEqual(goal().reviewGeneration, 5)
    }

    @MainActor func testARecordedNewCheckTimeResetsFailedAsks() async throws {
        let (c, root, id, owner) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let start = Date()
        dueCheck(c, now: start)
        let first = try await startCheckAsk(c, now: start)
        finishTurn(c, first, status: "completed")
        let second = try await startCheckAsk(c, now: start.addingTimeInterval(GoalCheck.askAgainAfter))
        finishTurn(c, second, status: "failed")
        let check = c.state.goals![0].checks[0]
        XCTAssertEqual(check.timesAsked, 1)
        XCTAssertEqual(check.consecutiveAskFailures, 1)
        let retryTime = try XCTUnwrap(check.nextAskAt)
        let third = try await startCheckAsk(c, now: retryTime)
        let nextTime = retryTime.addingTimeInterval(600)
        let updated = try c.updateGoal(managerID: owner, args: [
            "goal_id": id, "expected_revision": c.state.goals![0].revision, "work_state": "external",
            "external_checks": [["id": check.id, "condition": check.condition, "check_method": check.method,
                                 "next_check_at": ISO8601DateFormatter().string(from: nextTime)]],
        ], now: retryTime)
        XCTAssertEqual(updated.checks[0].id, check.id)
        XCTAssertNil(updated.checks[0].requestedAt)
        XCTAssertNil(updated.checks[0].consecutiveAskFailures)
        XCTAssertEqual(updated.checks[0].timesAsked, 0)
        XCTAssertNil(c.leadTurnFailure(updated), "The retry rescheduled the check before finishing")
        await c.goalWorkTasks[id]?.value
        finishTurn(c, third, status: "completed")
        XCTAssertEqual(c.state.goals![0].checks[0].timesAsked, 0, "The old turn cannot debit a newly recorded time")
        XCTAssertNil(c.leadTurnFailure(c.state.goals![0]))
        let next = try await startCheckAsk(c, now: nextTime)
        finishTurn(c, next, status: "completed")
        XCTAssertEqual(c.state.goals?[0].checks[0].timesAsked, 1)
    }

    @MainActor func testCheckAskBackoffDoublesFromFailureThenCapsAtOneHour() async throws {
        let (c, root, _, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var now = Date().addingTimeInterval(-1800)
        dueCheck(c, now: now)
        for (attempt, minutes) in [5, 10, 20, 40, 60, 60].enumerated() {
            let turn = try await startCheckAsk(c, now: now)
            finishTurn(c, turn, status: "failed")
            let check = c.state.goals![0].checks[0]
            let failedAt = try XCTUnwrap(check.lastAskFailureAt)
            now = failedAt.addingTimeInterval(Double(minutes * 60))
            XCTAssertEqual(check.nextAskAt, now)
            try c.reconcileGoals(now: now.addingTimeInterval(-1))
            XCTAssertEqual(c.state.goals?[0].reviewGeneration, attempt + 1)
        }
        _ = try await startCheckAsk(c, now: now)
        XCTAssertEqual(c.state.goals?[0].reviewGeneration, 7)
    }

    @MainActor func testCompletedCheckAskResetsFailureBackoff() async throws {
        let (c, root, _, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: ["failed", "failed"])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var now = Date()
        dueCheck(c, now: now)
        let goal = { c.state.goals![0] }
        for _ in 1...2 {
            try c.reconcileGoals(now: now)
            try await c.deliverGoalReviews()
            now = try XCTUnwrap(goal().checks[0].nextAskAt)
        }
        XCTAssertEqual(goal().checks[0].consecutiveAskFailures, 2)
        let recovery = try await startCheckAsk(c, now: now)
        finishTurn(c, recovery, status: "completed")
        XCTAssertNil(goal().checks[0].consecutiveAskFailures)
        XCTAssertNil(goal().checks[0].lastAskFailureAt)
        XCTAssertNil(c.leadTurnFailure(goal()))
        XCTAssertEqual(goal().checks[0].nextAskAt, now.addingTimeInterval(GoalCheck.askAgainAfter))
        let newFailure = try await startCheckAsk(c, now: now.addingTimeInterval(GoalCheck.askAgainAfter))
        finishTurn(c, newFailure, status: "failed")
        let check = goal().checks[0]
        XCTAssertEqual(check.timesAsked, 1)
        XCTAssertEqual(check.consecutiveAskFailures, 1)
        XCTAssertEqual(check.nextAskAt, check.lastAskFailureAt?.addingTimeInterval(GoalCheck.askAgainAfter))
    }

    @MainActor func testFailedTurnsNotStartedForACheckDoNotAffectItsAttempts() async throws {
        let (c, root, _, owner) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: ["failed"])
        defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let now = Date()
        dueCheck(c, now: now)
        let goal = { c.state.goals![0] }

        finishTurn(c, "earlier-failure", status: "failed")
        try c.reconcileGoals(now: now)
        try await c.send(owner, text: "User-initiated turn")
        XCTAssertTrue(c.state.sessions[0].lastOutcome.hasPrefix("failed"))
        XCTAssertEqual(goal().checks[0].timesAsked, 0)
        XCTAssertNil(goal().checks[0].consecutiveAskFailures)
        XCTAssertNil(c.leadTurnFailure(goal()))

        try await c.deliverGoalReviews()
        let ask = try XCTUnwrap(c.state.sessions[0].activeTurn)
        finishTurn(c, ask, status: "failed")
        XCTAssertEqual(goal().checks[0].consecutiveAskFailures, 1)
        let before = goal().checks[0]
        finishTurn(c, ask, status: "failed")
        try await c.send(owner, text: "Another user-initiated turn")
        finishTurn(c, try XCTUnwrap(c.state.sessions[0].activeTurn), status: "failed")
        XCTAssertEqual(goal().checks[0], before)
        XCTAssertNotNil(goal().checkRetryFailure, "An unrelated failure leaves the retry budget and failure history intact")
        XCTAssertNil(c.leadTurnFailure(goal()), "The older check failure does not speak for the new failed turn")
    }

    @MainActor func testCheckRetryBackoffSurvivesRestartAndRemoteWorkspaceRoundTrip() async throws {
        let root: URL
        var now = Date()
        do {
            let (c, fixtureRoot, _, _) = try fixture()
            root = fixtureRoot
            defer { c.client.disconnect() }
            let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: ["failed", "failed"])
            defer { withExtendedLifetime(peer) {} }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            dueCheck(c, now: now, background: true)
            for _ in 1...2 {
                try c.reconcileGoals(now: now)
                try await c.deliverGoalReviews()
                now = try XCTUnwrap(c.state.goals?[0].checks[0].nextAskAt)
            }
            c.reconcileBackgroundGoals()
            c.flushSaves()
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let reloaded = try Coordinator(directory: root.appendingPathComponent("data"))
        reloaded.state.sessions[0].activity = "Idle" // Simulate the provider confirming idle after reconnect.
        let goal = try XCTUnwrap(reloaded.state.goals?.first)
        XCTAssertEqual(goal.checks[0].consecutiveAskFailures, 2)
        XCTAssertEqual(goal.checks[0].nextAskAt, now)
        XCTAssertNotNil(reloaded.leadTurnFailure(goal))
        XCTAssertEqual(goal.backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
        try reloaded.reconcileGoals(now: now.addingTimeInterval(-1))
        XCTAssertEqual(reloaded.state.goals?[0].reviewGeneration, 2)
        try reloaded.reconcileGoals(now: now)
        XCTAssertEqual(reloaded.state.goals?[0].reviewGeneration, 3)

        let wire = HostWorkspaceMapping.goal(goal)
        let wireData = try JSONEncoder().encode(wire)
        let decoded = try JSONDecoder().decode(type(of: wire), from: wireData)
        let remote = HostWorkspaceMapping.goal(decoded, entries: [])
        XCTAssertEqual(remote.checks[0].consecutiveAskFailures, 2)
        XCTAssertEqual(remote.checks[0].nextAskAt, now)
        XCTAssertEqual(reloaded.leadTurnFailure(remote), reloaded.leadTurnFailure(goal))
    }

    /// A check asked about by an older version counts as one ask, and a new time starts over.
    @MainActor func testAskingAgainAcrossUpgradeAndAfterANewTime() throws {
        let (c, root, _, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        var old = GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-7200))
        old.requestedAt = now.addingTimeInterval(-7000)
        XCTAssertNil(old.askCount)
        let data = try JSONEncoder().encode(old)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["askCount"], "As an older version saved it")
        XCTAssertNil(fields["consecutiveAskFailures"])
        let decoded = try JSONDecoder().decode(GoalCheck.self, from: data)
        XCTAssertEqual(decoded.nextAskAt, old.requestedAt?.addingTimeInterval(GoalCheck.askAgainAfter))
        c.state.goals?[0].workState = "external"; c.state.goals?[0].checks = [decoded]
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        XCTAssertNil(c.goalAttentionKind(c.state.goals![0], now: now))
        try c.reconcileGoals(now: now)
        XCTAssertEqual(c.state.goals![0].checks[0].timesAsked, 1)
        // ymux_update_goal's external_checks replaces the list, so the count starts over.
        c.state.goals?[0].checks = [GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(60))]
        XCTAssertEqual(c.state.goals![0].checks[0].timesAsked, 0)
    }
    /// A check held by a running worker comes back to the lead on its own, so it isn't shown
    /// as overdue meanwhile. On a goal that's the lead's own to do, nothing would ask again.
    @MainActor func testAnAskedCheckIsOnlyShownWhenNothingWillAskAgain() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        var check = GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-7200))
        check.requestedAt = now.addingTimeInterval(-7000)
        c.state.goals?[0].workState = "external"; c.state.goals?[0].checks = [check]
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Computing", workspace: c.state.sessions[0].workspace)
        worker.parentID = owner; worker.goalID = id; worker.threadID = "worker"; worker.activity = "Running"; worker.activeTurn = "worker-turn"
        c.state.sessions.append(worker)
        let generation = c.state.goals![0].reviewGeneration
        try c.reconcileGoals(now: now)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        XCTAssertNil(c.goalAttentionKind(c.state.goals![0], now: now))
        c.state.sessions.removeAll { $0.id == worker.id }
        c.state.goals?[0].workState = "agent"
        XCTAssertEqual(c.goalAttentionKind(c.state.goals![0], now: now), .checkNeedsUpdate)
    }

    /// #239: the lead waits for the check, the check waited for the worker, and the
    /// worker waited for the lead. A worker that's waiting no longer holds the check.
    @MainActor func testADueCheckWakesTheLeadPastAWorkerWaitingForIt() async throws {
        let (c, root, id, owner) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let now = Date()
        c.state.goals?[0].workState = "external"
        c.state.goals?[0].checks = [GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-10))]
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Report worker", workspace: c.state.sessions[0].workspace)
        worker.parentID = owner; worker.goalID = id; worker.threadID = "worker-thread"; worker.activity = "Running"; worker.activeTurn = "worker-turn"
        c.state.sessions.append(worker)
        let goal = { c.state.goals![0] }

        // Running, it's real work: the check holds, and the goal names what it holds for.
        try c.reconcileGoals(now: now)
        XCTAssertNil(goal().checks[0].requestedAt)
        XCTAssertEqual(c.dueCheckBlockers(goal()).map(\.title), ["Report worker"])

        // Inside the wait tool, nothing holds the check back.
        let wait = Task { await c.waitForInbox(worker.id, timeout: 30) }
        for _ in 0..<200 where !c.waitingSessionIDs.contains(worker.id) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(c.waitingSessionIDs.contains(worker.id))
        XCTAssertTrue(c.dueCheckBlockers(goal()).isEmpty)
        try c.reconcileGoals(now: now)
        XCTAssertEqual(goal().checks[0].requestedAt, now)
        XCTAssertEqual(goal().reviewEvents?.map(\.delivery), ["pending"])

        // The lead gets one review, however many passes run.
        for _ in 0..<5 { try c.reconcileGoals(now: now.addingTimeInterval(600)) }
        XCTAssertEqual(goal().reviewEvents?.count, 1)
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.filter { $0.sessionID == owner }.count, 1)
        XCTAssertTrue(c.waitingSessionIDs.contains(worker.id), "The worker's wait isn't disturbed")

        // The lead's message ends the wait, so the workflow continues.
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        _ = try c.sendMessage(from: owner, to: worker.id, text: "ready")
        let result = await wait.value
        XCTAssertEqual((result["messages"] as? [Object])?.count, 1)
        XCTAssertFalse(c.waitingSessionIDs.contains(worker.id))
    }
    /// A lead that's running or waiting itself still holds its own check, and so does
    /// another worker that's doing real work beside a waiting one.
    @MainActor func testRealWorkStillHoldsADueCheck() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        c.state.goals?[0].workState = "external"
        c.state.goals?[0].checks = [GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-10))]
        func worker(_ title: String) -> Session {
            var s = Session(projectID: c.state.sessions[0].projectID, title: title, workspace: c.state.sessions[0].workspace)
            s.parentID = owner; s.goalID = id; s.threadID = title; s.activity = "Running"; s.activeTurn = title
            return s
        }
        let waiting = worker("Waiting"), computing = worker("Computing")
        c.state.sessions += [waiting, computing]
        c.waitingSessionIDs.insert(waiting.id)
        try c.reconcileGoals(now: now)
        XCTAssertNil(c.state.goals![0].checks[0].requestedAt)
        XCTAssertEqual(c.dueCheckBlockers(c.state.goals![0]).map(\.title), ["Computing"])

        c.state.sessions.removeAll { $0.id == computing.id }
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "lead-turn"
        try c.reconcileGoals(now: now)
        XCTAssertNil(c.state.goals![0].checks[0].requestedAt, "A lead's running turn still holds its check")
        XCTAssertEqual(c.dueCheckBlockers(c.state.goals![0]).map(\.id), [owner])

        // The rest of the app still counts a waiting worker as the goal's work.
        XCTAssertEqual(Set(c.goalWork(c.state.goals![0]).map(\.id)), [owner, waiting.id])
        c.waitingSessionIDs.removeAll()
    }

}
