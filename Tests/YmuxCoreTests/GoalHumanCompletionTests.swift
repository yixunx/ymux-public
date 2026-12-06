import XCTest
@testable import YmuxCore

final class GoalHumanCompletionTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-human-completion-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true)
        manager.threadID = "manager-thread"; c.state.sessions = [manager]
        return (c, root, manager.id)
    }
    private func encoded(_ value: Snapshot) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(value)
    }
    @MainActor func testRootCannotBeCreatedAlreadyDone() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["title": "Finished", "status": "done", "completion_evidence": "Verified"]))
        XCTAssertTrue((c.state.goals ?? []).isEmpty)
    }
    @MainActor func testLegacyRootRejectionIsAtomicAndDoesNotArchiveWorkers() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var goal = Goal(managerID: manager, title: "Legacy root"); goal.humanActions = ["Review"]
        c.state.goals = [goal]
        var worker = Session(projectID: "meta", title: "Idle", workspace: root.path); worker.parentID = manager; worker.goalID = goal.id
        c.state.sessions.append(worker)
        let before = try encoded(c.state)
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": 0, "status": "done", "human_actions": [], "completion_evidence": "Verified", "ledger_message": "Premature completion"])) { error in
            XCTAssertTrue(error.localizedDescription.contains("human"))
        }
        XCTAssertEqual(try encoded(c.state), before)
    }
    @MainActor func testCurrentToolRejectsRootClosure() async throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Root"])
        let arguments: Object = ["goal_id": goal.id, "expected_revision": goal.revision, "status": "done", "completion_evidence": "Verified"]
        do {
            let call = "direct-close"
            await c.client.onRequest?(1, "item/tool/call", ["threadId": "manager-thread", "callId": call, "tool": "ymux_update_goal", "arguments": arguments])
            let result = object(try JSONSerialization.jsonObject(with: Data(c.state.toolResults[call]!.utf8)))
            XCTAssertEqual(result["success"] as? Bool, false)
            XCTAssertTrue(c.state.toolResults[call]!.contains("human"))
            XCTAssertEqual(c.state.goals![0].status, "active"); XCTAssertEqual(c.state.goals![0].revision, goal.revision)
        }
    }
    @MainActor func testReorganizingRootCannotGrantCompletionPermissionAndPersists() throws {
        let (root, manager, id) = try { () throws -> (URL, String, String) in
            let (c, root, manager) = try fixture()
            let parent = try c.updateGoal(managerID: manager, args: ["title": "Parent"])
            let goal = try c.updateGoal(managerID: manager, args: ["title": "Root to organize"])
            try c.setGoalParent(goal.id, parentID: parent.id, expectedRevision: goal.revision, caller: manager)
            return (root, manager, goal.id)
        }()
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = try Coordinator(directory: root)
        let moved = restored.state.goals!.first { $0.id == id }!
        XCTAssertNotNil(moved.parentGoalID)
        XCTAssertThrowsError(try restored.updateGoal(managerID: manager, args: ["goal_id": moved.id, "expected_revision": moved.revision, "status": "done", "completion_evidence": "Verified"]))
        XCTAssertEqual(restored.goalInfo(moved)["agent_can_complete"] as? Bool, false)
    }
    @MainActor func testAgentSubgoalCanCompleteButPromotedSubgoalCannot() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Parent"])
        let child = try c.updateGoal(managerID: manager, args: ["title": "Child", "parent_goal_id": parent.id])
        let done = try c.updateGoal(managerID: manager, args: ["goal_id": child.id, "expected_revision": child.revision, "status": "done", "completion_evidence": "Verified child"])
        XCTAssertEqual(done.status, "done"); XCTAssertNotNil(done.completedAt)
        XCTAssertEqual(c.goalInfo(done)["agent_can_complete"] as? Bool, true)
        try c.setGoalStatus(child.id, status: "active")
        try c.setGoalParent(child.id, parentID: nil, expectedRevision: c.state.goals!.first { $0.id == child.id }!.revision)
        let promoted = c.state.goals!.first { $0.id == child.id }!
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": child.id, "expected_revision": promoted.revision, "status": "done", "completion_evidence": "Verified child"]))
    }
    @MainActor func testExplicitChildRemainsClosableButInvalidParentDoesNot() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Parent"])
        var legacy = Goal(managerID: manager, title: "Legacy child"); legacy.parentGoalID = parent.id; legacy.requiresHumanCompletion = false
        c.state.goals?.append(legacy)
        XCTAssertEqual(legacy.requiresHumanCompletion, false)
        let done = try c.updateGoal(managerID: manager, args: ["goal_id": legacy.id, "expected_revision": 0, "status": "done", "completion_evidence": "Verified legacy child"])
        XCTAssertEqual(done.status, "done")
        var orphan = Goal(managerID: manager, title: "Invalid child"); orphan.parentGoalID = "missing"
        c.state.goals?.append(orphan)
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": orphan.id, "expected_revision": 0, "status": "done", "completion_evidence": "Cannot verify parent"]))
    }
    @MainActor func testHumanCreatedGoalRemainsProtectedAfterHumanOrganization() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Parent"])
        let goal = try c.createGoal(title: "User assignment", detail: "", projectIDs: [], workState: .human, humanAction: "Review")
        XCTAssertEqual(goal.requiresHumanCompletion, true)
        c.state.goals?[1].managerID = manager
        try c.setGoalParent(goal.id, parentID: parent.id, expectedRevision: goal.revision)
        let moved = c.state.goals![1]
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": moved.revision, "status": "done", "completion_evidence": "Verified", "human_actions": []]))
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertEqual(c.state.goals![1].status, "done")
    }
    @MainActor func testReviewHandoffStaysActiveQuietAndHumanCanCloseAndReopen() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Review result"], automaticOwner: true)
        let ready = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "completion_evidence": "Verified output", "ledger_message": "Result ready for your review.", "work_state": "human", "human_actions": ["Review the result and mark the goal done or reply with changes."]])
        XCTAssertEqual(ready.status, "active"); XCTAssertEqual(c.goalWorkState(ready), .human); XCTAssertNil(ready.completedAt)
        let generation = ready.reviewGeneration, ledger = c.goalLedger(goal.id)
        for _ in 0..<5 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation); XCTAssertEqual(c.goalLedger(goal.id), ledger)
        try c.setGoalStatus(goal.id, status: "done")
        let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertEqual(saved.goals![0].status, "done"); XCTAssertNotNil(saved.goals![0].completedAt)
        try c.setGoalStatus(goal.id, status: "active")
        XCTAssertEqual(c.state.goals![0].status, "active"); XCTAssertNil(c.state.goals![0].completedAt)
    }
}
