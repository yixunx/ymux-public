import XCTest
@testable import YmuxCore

final class GoalTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-test-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        var worker = Session(projectID: "alpha", title: "Worker", workspace: dir.path, readOnly: true); worker.threadID = "worker-thread"; worker.parentID = manager.id
        c.state.sessions = [manager, worker]
        return (c, dir, manager.id, worker.id)
    }
    func testCurrentGoalsDecodeAndRoundTrip() throws {
        let legacy = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(Snapshot()))
        XCTAssertEqual(legacy.goals?.count, 0)
        var state = legacy
        var goal = Goal(managerID: "manager", title: "Ship")
        goal.checks = [GoalCheck(condition: "Build published", method: "Read release API", nextCheck: Date(timeIntervalSince1970: 1234))]
        goal.reviewState = "unknown"; state.goals = [goal]
        let decoded = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.goals?.first?.id, goal.id)
        XCTAssertEqual(decoded.goals?.first?.checks, goal.checks)
        XCTAssertEqual(decoded.goals?.first?.reviewState, "unknown")
    }
    @MainActor func testCombinedActualWorkHumanActionsChecksAndCompletionEvidence() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let date = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        var goal = try c.updateGoal(managerID: manager, args: ["title": "Ship", "human_actions": ["Approve PR 12"], "external_checks": [["condition": "CI green", "check_method": "Read CI run", "next_check_at": date]]])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        c.state.sessions[1].activity = "Running"; c.state.sessions[1].activeTurn = "work"
        XCTAssertEqual(c.goalLabels(goal), ["Agents working", "Your action", "External wait"])
        c.attention = [Attention(id: "a", wireID: 1, method: "approval", params: [:], sessionID: worker, generation: 0)]
        XCTAssertFalse(c.goalLabels(goal).contains("Agents working")); XCTAssertTrue(c.goalAttention(goal)!.contains("Worker"))
        c.attention = []; c.state.sessions[1].activity = "Idle"; c.state.sessions[1].activeTurn = nil
        XCTAssertFalse(c.goalLabels(goal).contains("Agents working"))
        goal = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": [], "external_checks": [], "completion_evidence": "PR merged; all checks pass"])
        XCTAssertEqual(c.goalLabels(goal), ["Evidence recorded"])
        XCTAssertEqual(goal.status, "active", "Evidence alone does not implicitly close the goal")
    }
    @MainActor func testBookkeepingDiagnosticsNeverClaimHumanAction() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        var goal = Goal(managerID: manager, title: "Live measurements incomplete")
        c.state.goals = [goal]
        XCTAssertEqual(c.goalAttentionKind(goal), .nextStepMissing)
        XCTAssertFalse(c.needsHumanAction(goal))
        XCTAssertEqual(c.goalLabels(goal), ["Next step missing"])
        goal.checks = [GoalCheck(condition: "Measurement available", method: "Inspect evidence", nextCheck: now.addingTimeInterval(-1))]
        goal.checks[0].requestedAt = now.addingTimeInterval(-2)
        // ymux still asks again by itself, so there's nothing to show yet (#250).
        XCTAssertNotEqual(c.goalAttentionKind(goal, now: now), .checkNeedsUpdate)
        goal.checks[0].askCount = GoalCheck.askLimit
        XCTAssertEqual(c.goalAttentionKind(goal, now: now), .checkNeedsUpdate)
        XCTAssertFalse(c.needsHumanAction(goal))
        XCTAssertTrue(c.goalLabels(goal, now: now).contains("Manager check overdue"))
        goal.reviewState = "none"; goal.checks = []; goal.completionEvidence = "Plans updated; live measurements remain incomplete"
        XCTAssertEqual(c.goalLabels(goal), ["Evidence recorded"])
        XCTAssertFalse(c.needsHumanAction(goal))
        goal.humanActions = ["Supply the measurement"]
        XCTAssertTrue(c.needsHumanAction(goal))
        goal.humanActions = []; c.state.sessions[1].goalID = goal.id
        c.attention = [Attention(id: "input", wireID: 1, method: "approval", params: [:], sessionID: worker, generation: 0)]
        XCTAssertEqual(c.goalAttentionKind(goal), .inputRequested)
        XCTAssertTrue(c.needsHumanAction(goal))
        c.state.sessions[1].archived = true
        XCTAssertFalse(c.needsHumanAction(goal)); XCTAssertNil(c.goalAttentionKind(goal))
    }
    @MainActor func testIncompleteChecksBecomeHumanClarification() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Deploy", "external_checks": [["condition": "Someone deploys", "check_method": ""], ["condition": "Build passes", "check_method": "Read CI", "next_check_at": "yesterday"]]])
        XCTAssertTrue(goal.checks.isEmpty); XCTAssertEqual(goal.humanActions.count, 2)
        XCTAssertTrue(goal.humanActions[0].contains("Clarify")); XCTAssertNil(c.goalAttention(goal))
    }
    @MainActor func testCompletionQueuesOnlyAssociatedGoalAndRejectsStaleUpdate() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Ship"])
        let other = try c.updateGoal(managerID: manager, args: ["title": "Other", "human_actions": ["Choose a date"]])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        let turn: Object = ["id": "t1", "status": "completed", "items": [["type": "agentMessage", "text": "Result"]]]
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": turn])
        let changed = c.state.goals!.first { $0.id == goal.id }!
        XCTAssertEqual(changed.reviewState, "pending"); XCTAssertGreaterThan(changed.revision, goal.revision)
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": turn])
        XCTAssertEqual(c.state.goals!.first { $0.id == goal.id }!.revision, changed.revision)
        XCTAssertEqual(c.state.goals!.first { $0.id == other.id }!.reviewState, "none")
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": ["Lost race"]]))
    }
    @MainActor func testOrphanHasVisibleNextActionAndOnlyOneAutomaticRepairRequest() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "No next step"])
        XCTAssertNotNil(c.goalAttention(goal))
        try c.reconcileGoals(); let revision = c.state.goals![0].revision
        c.state.goals?[0].reviewState = "none"
        for _ in 0..<10 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].revision, revision); XCTAssertEqual(c.state.goals![0].reviewState, "none")
        XCTAssertNotNil(c.goalAttention(c.state.goals![0]))
    }
    @MainActor func testSnoozeSuppressesEventsAndOverdueChecksResumeOnce() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Wait", "external_checks": [["condition": "CI", "check_method": "Read CI", "next_check_at": ISO8601DateFormatter().string(from: now.addingTimeInterval(120))]]])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        try c.setGoalStatus(goal.id, status: "snoozed", until: now.addingTimeInterval(240), now: now)
        c.goalEvent(sessionID: worker, reason: "Finished")
        try c.reconcileGoals(now: now.addingTimeInterval(180))
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        try c.reconcileGoals(now: now.addingTimeInterval(300))
        XCTAssertEqual(c.state.goals![0].status, "active"); XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        let revision = c.state.goals![0].revision
        try c.reconcileGoals(now: now.addingTimeInterval(400)); XCTAssertEqual(c.state.goals![0].revision, revision)
        XCTAssertNotNil(c.state.goals![0].checks[0].requestedAt)
        c.state.goals?[0].checks[0].nextCheck = Date.distantPast
        c.state.goals?[0].checks[0].askCount = GoalCheck.askLimit
        c.state.goals?[0].reviewState = "none"
        XCTAssertTrue(c.goalAttention(c.state.goals![0])!.contains("scheduled check"))
    }
    /// #185: a waiting goal's checks, and whether ymux already asked the lead,
    /// survive a restart, so a reopened app neither drops nor repeats a reminder.
    @MainActor func testScheduledChecksSurviveRestartAndRemindOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-checks-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let at = { (offset: TimeInterval) in ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
        var first: Coordinator? = try Coordinator(directory: dir)
        let manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true)
        first!.state.sessions = [manager]
        let goal = try first!.updateGoal(managerID: manager.id, args: ["title": "Wait", "external_checks": [
            ["condition": "CI green", "check_method": "Read the CI run", "next_check_at": at(120)],
            ["condition": "Release published", "check_method": "Read the releases page", "next_check_at": at(3600)]]])
        first!.state.goals?[0].reviewState = "none"
        try first!.reconcileGoals(now: now.addingTimeInterval(180))
        XCTAssertEqual(first!.state.goals![0].reviewState, "pending")
        let saved = first!.state.goals![0].checks
        XCTAssertEqual(saved.map { $0.state(now: now.addingTimeInterval(180)) }, [.askedLead(now.addingTimeInterval(180)), .scheduled])
        first = nil

        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.goals?.first?.id, goal.id)
        let checks = restored.state.goals![0].checks
        XCTAssertEqual(checks.map(\.condition), saved.map(\.condition))
        XCTAssertEqual(checks.map(\.method), saved.map(\.method))
        for (a, b) in zip(checks, saved) { XCTAssertEqual(a.nextCheck.timeIntervalSince1970, b.nextCheck.timeIntervalSince1970, accuracy: 0.001) }
        XCTAssertNotNil(checks[0].requestedAt)
        XCTAssertNil(checks[1].requestedAt)
        restored.state.goals?[0].reviewState = "none"
        let generation = restored.state.goals![0].reviewGeneration
        try restored.reconcileGoals(now: now.addingTimeInterval(240))
        XCTAssertEqual(restored.state.goals![0].reviewGeneration, generation, "A check already asked about isn't asked again after a restart")
        try restored.reconcileGoals(now: now.addingTimeInterval(3700))
        XCTAssertEqual(restored.state.goals![0].reviewGeneration, generation + 1, "The later check still reminds the lead after a restart")
        XCTAssertEqual(restored.state.goals![0].checks[1].state(now: now.addingTimeInterval(3700)), .askedLead(now.addingTimeInterval(3700)))
    }
    @MainActor func testDoneArchivesIdleWorkersDefersBusyAndReuseKeepsIdentityPermissions() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Finish"])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        c.state.sessions[1].activity = "Running"; c.state.sessions[1].activeTurn = "live"
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertFalse(c.state.sessions[1].archived); XCTAssertEqual(c.state.sessions[1].activeTurn, "live")
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": ["id": "live", "status": "completed"]])
        try c.reconcileGoals()
        XCTAssertTrue(c.state.sessions[1].archived); XCTAssertEqual(c.state.goals![0].reviewState, "none")
        try c.archive(worker) // Explicit human unarchive cancels deferred retirement.
        try c.reconcileGoals(); XCTAssertFalse(c.state.sessions[1].archived)
        XCTAssertNil(c.state.sessions[1].goalArchiveRevision)
        try c.archive(worker)
        let next = try c.updateGoal(managerID: manager, args: ["title": "Next"])
        let reused = try c.reuseWorker(worker, goalID: next.id, managerID: manager, expectedRevision: c.state.sessions[1].revision)
        XCTAssertEqual(reused.threadID, "worker-thread"); XCTAssertTrue(reused.readOnly); XCTAssertFalse(reused.archived)
        XCTAssertEqual(reused.goalID, next.id); XCTAssertNil(reused.goalArchiveRevision)
    }
    @MainActor func testUnknownAttentionAndNewHumanWorkDeferCleanup() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Finish"])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        c.state.sessions[1].activity = "Unknown"
        try c.setGoalStatus(goal.id, status: "done"); XCTAssertFalse(c.state.sessions[1].archived)
        c.state.sessions[1].activity = "Idle"
        c.attention = [Attention(id: "a", wireID: 1, method: "approval", params: [:], sessionID: worker, generation: 0)]
        c.cleanupGoalWorkers(); XCTAssertFalse(c.state.sessions[1].archived)
        c.attention = []; c.state.sessions[1].revision += 1 // newer human intent
        c.cleanupGoalWorkers(); XCTAssertFalse(c.state.sessions[1].archived)
    }
    @MainActor func testScopedPaginationAndNestedManagerIsolation() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        var middle = Session(projectID: "meta", title: "Middle", workspace: dir.path, manager: true); middle.parentID = manager
        c.state.sessions.append(middle)
        for n in 0..<55 { _ = try c.updateGoal(managerID: manager, args: ["title": "Goal \(n)", "human_actions": ["Review"]]) }
        let privateGoal = try c.updateGoal(managerID: middle.id, args: ["title": "Middle only"])
        var ids: [String] = [], cursor = ""
        repeat {
            let response = try c.goalTool("ymux_list_goals", managerID: manager, args: ["limit": 20, "after_id": cursor]) as! Object
            let page = response["goals"] as! [Object]; XCTAssertLessThanOrEqual(page.count, 20)
            XCTAssertTrue(page.allSatisfy { $0["detail"] == nil })
            ids += page.map { string($0["id"]) }; cursor = string(response["next_id"])
        } while !cursor.isEmpty
        XCTAssertEqual(Set(ids).count, 56); XCTAssertTrue(ids.contains(privateGoal.id))
        XCTAssertNoThrow(try c.goalTool("ymux_read_goal", managerID: manager, args: ["goal_id": privateGoal.id]))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": privateGoal.id, "expected_revision": privateGoal.revision]))
        XCTAssertThrowsError(try c.assignGoal(worker, goalID: privateGoal.id, managerID: middle.id, expectedRevision: 0))
        XCTAssertThrowsError(try c.archive(middle.id))
    }
    @MainActor func testBusyManagerCoalescesAndDispatchesOneBoundedReview() async throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Review", "human_actions": ["Review results"]])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "busy"
        for _ in 0..<3 { c.goalEvent(sessionID: worker, reason: "Result changed") }
        try await c.deliverGoalReviews(); XCTAssertTrue(c.state.receipts.isEmpty)
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        try await c.deliverGoalReviews(); XCTAssertEqual(c.state.receipts.count, 1)
        XCTAssertEqual(c.state.receipts[0].state, "Accepted"); XCTAssertTrue(c.state.receipts[0].detail.contains(goal.id))
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        try await c.deliverGoalReviews(); XCTAssertEqual(c.state.receipts.count, 1)
    }
    @MainActor func testEventDuringDispatchIsRetainedForNextReview() async throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(delayTurns: true); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Review", "human_actions": ["Review"]])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        try c.requestGoalReview(goal.id)
        let task = Task { try await c.deliverGoalReviews() }
        for _ in 0..<100 {
            if c.state.goals![0].reviewState == "sending" { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(c.state.goals![0].reviewState, "sending")
        c.goalEvent(sessionID: worker, reason: "New result arrived during dispatch")
        try await task.value
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.receipts.count, 1)
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.count, 1, "Busy manager must not get a competing turn")
    }
    /// #406: a lost response counts as not delivered, and the update goes again by itself.
    @MainActor func testALostReviewResponseGoesAgain() async throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(dropTurns: true); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Review", "human_actions": ["Review"]])
        try c.requestGoalReview(goal.id)
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertEqual(c.state.receipts.count, 1)
        XCTAssertNil(c.goalAttention(c.state.goals![0]))
        let second = try WebSocketFixture(); defer { withExtendedLifetime(second) {} }
        try await c.client.connect(endpoint: second.endpoint, token: "fixture")
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil; c.updateRetry = [:]
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.map(\.state), ["Outcome unknown", "Accepted"])
        XCTAssertTrue(c.state.receipts[1].detail.hasPrefix(Coordinator.resendNote))
    }
    @MainActor func testRestartTakesAnInterruptedSendAsNotDelivered() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        _ = try c.updateGoal(managerID: manager, args: ["title": "Review"])
        c.state.goals?[0].reviewState = "sending"; c.recoverUncertainDeliveries()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertTrue(c.withResendNote(manager, "x").hasPrefix(Coordinator.resendNote))
    }
    @MainActor func testAutomaticReviewCannotDispatchWithoutActiveOwnedGoal() async throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.sessions[0].intent = "ymux goal reconciliation for IDs: old-goal"
        do { try await c.send(worker, text: "Unscoped work", caller: "manager:" + manager, expectedRevision: 0); XCTFail("Expected missing-goal rejection") } catch {}
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertTrue((c.state.goals ?? []).isEmpty)
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Closed"])
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
        try c.setGoalStatus(goal.id, status: "snoozed", until: Date().addingTimeInterval(60))
        do { try await c.send(worker, text: "Inactive work", caller: "manager:" + manager, expectedRevision: c.state.sessions[1].revision); XCTFail("Expected snooze guard") } catch {}
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testRemovedToolRouteAndWorkerBoundary() async throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        c.projects = [Project(name: "Meta", path: "meta", workspaces: [])]
        let command = jsonText(["ymux_action": "ymux_update_goal", "arguments": ["title": "Legacy goal", "human_actions": ["Review output"]]])
        await c.client.onRequest?(1, "item/tool/call", ["threadId": "manager-thread", "callId": "legacy-goal", "tool": "ymux_send_instruction", "arguments": ["session_id": manager, "expected_revision": 0, "instruction": command]])
        XCTAssertEqual(c.state.goals?.count, 0); XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertTrue(c.state.toolResults["legacy-goal"]!.contains("false"))
        await c.client.onRequest?(2, "item/tool/call", ["threadId": "worker-thread", "callId": "worker-goal", "tool": "ymux_update_goal", "arguments": ["title": "Forbidden"]])
        XCTAssertEqual(c.state.goals?.count, 0); XCTAssertTrue(c.state.toolResults["worker-goal"]!.contains("require a manager"))
    }
}
