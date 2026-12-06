import XCTest
@testable import YmuxCore

final class GoalInteractionTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-ui-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "same", title: "Manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        var worker = Session(projectID: "same", title: "Worker", workspace: dir.path); worker.threadID = "worker-thread"; worker.parentID = manager.id
        c.state.sessions = [manager, worker]
        return (c, dir, manager.id, worker.id)
    }
    @MainActor func testFilteredOrderingSurvivesUpdatesAndPersistence() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try c.updateGoal(managerID: manager, args: ["title": "A"])
        let hidden = try c.updateGoal(managerID: manager, args: ["title": "Hidden"])
        let b = try c.updateGoal(managerID: manager, args: ["title": "B"])
        try c.moveGoal(b.id, direction: -1, among: [a.id, b.id])
        XCTAssertEqual(c.orderedGoals.map(\.id), [b.id, a.id, hidden.id])
        try c.renameGoal(b.id, title: "  Renamed  ", expectedRevision: b.revision)
        let next = try c.updateGoal(managerID: manager, args: ["title": "New"])
        XCTAssertEqual(c.orderedGoals.map(\.id), [b.id, a.id, hidden.id, next.id])
        XCTAssertEqual(c.orderedGoals.first?.title, "Renamed")
        XCTAssertEqual(c.orderedGoals.first?.reviewState, "none")
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertThrowsError(try c.renameGoal(b.id, title: "Race", expectedRevision: b.revision))
        XCTAssertThrowsError(try c.renameGoal(a.id, title: "  ", expectedRevision: a.revision))
        XCTAssertThrowsError(try c.renameGoal(a.id, title: String(repeating: "x", count: 201), expectedRevision: a.revision))
        let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertEqual(saved.goalOrder, [b.id, a.id, hidden.id])
        XCTAssertEqual(saved.goals?.first { $0.id == b.id }?.title, "Renamed")
        let old = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(Snapshot()))
        XCTAssertNil(old.goalOrder)
        let oldGoal = try JSONDecoder().decode(Goal.self, from: JSONEncoder().encode(a))
        XCTAssertNil(oldGoal.humanActionCompletions)
    }
    @MainActor func testActionCompletionIsDurableScopedAndCurrentActionGuarded() async throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let a = try c.updateGoal(managerID: manager, args: ["title": "A", "human_actions": ["Approve", "Choose date"]])
        let b = try c.updateGoal(managerID: manager, args: ["title": "B", "human_actions": ["Approve"]])
        let now = Date(timeIntervalSince1970: 1234)
        try c.completeHumanAction(a.id, action: "Approve", now: now)
        XCTAssertThrowsError(try c.completeHumanAction(a.id, action: "Approve"))
        let changed = c.state.goals![0]
        XCTAssertEqual(changed.humanActions, ["Choose date"])
        XCTAssertEqual(c.state.supervisorUpdates?.first?.createdAt, now)
        XCTAssertEqual(changed.reviewState, "pending")
        XCTAssertEqual(c.state.goals![1].revision, b.revision)
        XCTAssertEqual(c.state.goals![1].reviewState, "none")
        XCTAssertNil(changed.humanActionCompletions)
        let details = try c.goalTool("ymux_read_goal", managerID: manager, args: ["goal_id": a.id]) as! Object

        XCTAssertTrue(c.state.supervisorUpdates!.first!.detail.contains("Approve"))
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.count, 1)
        XCTAssertTrue(c.state.receipts[0].detail.contains(a.id)); XCTAssertFalse(c.state.receipts[0].detail.contains(b.id))
        try await c.deliverGoalReviews(); XCTAssertEqual(c.state.receipts.count, 1)
    }
    @MainActor func testUnchangedActionCanCompleteAfterUnrelatedGoalEvents() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let displayed = try c.updateGoal(managerID: manager, args: ["title": "Review", "human_actions": ["Approve", "Choose date"]])
        _ = c.orderedGoals // The view has already read its snapshot.
        try c.renameGoal(displayed.id, title: "Renamed review", expectedRevision: displayed.revision)
        c.queueGoalReview(displayed.id, reason: "Associated session finished")
        XCTAssertNotEqual(c.state.goals![0].revision, displayed.revision)
        try c.completeHumanAction(displayed.id, action: "Approve")
        XCTAssertEqual(c.orderedGoals[0].humanActions, ["Choose date"])
        XCTAssertEqual(c.state.supervisorUpdates?.count, 1)
        XCTAssertThrowsError(try c.completeHumanAction(displayed.id, action: "Approve"))
        XCTAssertThrowsError(try c.completeHumanAction(displayed.id, action: "Removed action"))
        XCTAssertEqual(c.state.supervisorUpdates?.count, 1)
    }
    @MainActor func testSnoozedDoneAndSendingActionsDoNotBypassReviewGuards() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        for status in ["snoozed", "done", "sending"] {
            let goal = try c.updateGoal(managerID: manager, args: ["title": status, "human_actions": ["Approve"]])
            let index = c.state.goals!.count - 1
            if status == "sending" { c.state.goals?[index].reviewState = "sending" }
            else { try c.setGoalStatus(goal.id, status: status, until: Date().addingTimeInterval(600)) }
            if status == "done" { XCTAssertThrowsError(try c.completeHumanAction(goal.id, action: "Approve")); continue }
            try c.completeHumanAction(goal.id, action: "Approve")
            XCTAssertEqual(c.state.goals![index].reviewState, status == "sending" ? "sending" : "none")
            XCTAssertNil(c.state.goals![index].humanActionCompletions)
        }
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testInteractionStateReloadsFromDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-disk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var owner: Coordinator? = try Coordinator(directory: dir)
        let manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true)
        owner!.state.sessions = [manager]
        let a = try owner!.updateGoal(managerID: manager.id, args: ["title": "A", "human_actions": ["Approve"]])
        let b = try owner!.updateGoal(managerID: manager.id, args: ["title": "B"])
        try owner!.completeHumanAction(a.id, action: "Approve")
        try owner!.renameGoal(b.id, title: "Renamed", expectedRevision: b.revision)
        try owner!.moveGoal(b.id, direction: -1, among: [a.id, b.id])
        owner = nil
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.orderedGoals.map(\.id), [b.id, a.id])
        XCTAssertEqual(restored.orderedGoals.first?.title, "Renamed")
        XCTAssertNil(restored.state.goals?[0].humanActionCompletions)
        XCTAssertTrue(restored.state.supervisorUpdates!.first!.detail.contains("Approve"))
        XCTAssertEqual(restored.state.goals?[0].reviewState, "pending")
    }
    @MainActor func testLegacyHistoryIsPreservedAndNewFeedbackUsesInbox() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        var goal = try c.updateGoal(managerID: manager, args: ["title": "A", "human_actions": ["Last"]])
        c.state.goals?[0].humanActionCompletions = (0..<50).map { HumanActionCompletion(action: "Action \($0)", completedAt: Date()) }
        try c.completeHumanAction(goal.id, action: "Last")
        goal = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "human_actions": [], "human_action_completions": []])
        XCTAssertEqual(goal.humanActionCompletions?.count, 50)
        XCTAssertEqual(goal.humanActionCompletions?.first?.action, "Action 0")
        let details = c.goalInfo(goal, details: true)


        XCTAssertTrue(c.state.supervisorUpdates!.first!.detail.contains("Last"))
    }
    /// #166: switching windows hands the coordinator each window's own selection back.
    @MainActor func testWindowSelectionRoundTripsWithoutNavigating() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try c.updateGoal(managerID: manager, args: ["title": "A"])
        let b = try c.updateGoal(managerID: manager, args: ["title": "B"])
        try c.assignGoal(worker, goalID: a.id, managerID: manager, expectedRevision: 0)
        c.ui.selectGoal(a.id); c.ui.selectedID = worker
        let first = c.ui.windowSelection
        XCTAssertEqual(first.sessionID, worker); XCTAssertEqual(first.goalID, a.id)
        // A new window starts empty, then opens goal B, whose lead also leads A.
        c.ui.restore(WorkspaceUIState.WindowSelection())
        XCTAssertNil(c.ui.selectedID); XCTAssertNil(c.ui.selectedGoalID); XCTAssertNil(c.ui.selectedProjectPath)
        c.ui.selectGoal(b.id)
        let second = c.ui.windowSelection
        XCTAssertEqual(second.sessionID, manager); XCTAssertEqual(second.goalID, b.id)
        let requests = (c.ui.goalDiscussionRequest, c.ui.conversationRequest, c.ui.newGoalRequest)
        for _ in 0..<2 {
            c.ui.restore(first); XCTAssertEqual(c.ui.windowSelection, first)
            // Selecting the shared lead alone would reconcile to another goal; the window's goal wins.
            c.ui.restore(second); XCTAssertEqual(c.ui.windowSelection, second)
        }
        XCTAssertTrue(requests == (c.ui.goalDiscussionRequest, c.ui.conversationRequest, c.ui.newGoalRequest), "restoring must not ask a window to navigate")
    }
    @MainActor func testGoalSelectionDistinguishesSameWorkspaceAndOtherGoals() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        var other = Session(projectID: "same", title: "Other manager", workspace: dir.path, manager: true); other.threadID = "other-thread"
        c.state.sessions.append(other)
        let a = try c.updateGoal(managerID: manager, args: ["title": "A", "human_actions": ["Approve"]])
        let b = try c.updateGoal(managerID: manager, args: ["title": "B"])
        let foreign = try c.updateGoal(managerID: other.id, args: ["title": "Foreign"])
        try c.assignGoal(worker, goalID: a.id, managerID: manager, expectedRevision: 0)
        c.ui.selectGoal(a.id)
        XCTAssertEqual(c.ui.selectedID, manager); XCTAssertEqual(c.ui.relatedSessionIDs, [manager, worker])
        c.ui.selectedID = worker; XCTAssertEqual(c.ui.highlightedGoalIDs, [a.id])
        c.ui.selectGoal(b.id); XCTAssertEqual(c.ui.selectedID, manager); XCTAssertEqual(c.ui.relatedSessionIDs, [manager])
        c.ui.selectedID = other.id; XCTAssertNil(c.ui.selectedGoalID); XCTAssertEqual(c.ui.highlightedGoalIDs, [foreign.id])
        c.ui.selectedID = manager; XCTAssertEqual(c.ui.highlightedGoalIDs, [a.id, b.id])
        XCTAssertTrue(c.needsHumanAction(a))
        XCTAssertEqual(c.goalGroup(a), "Your action")
        c.state.sessions[1].activity = "Running"; c.state.sessions[1].activeTurn = "live"
        XCTAssertEqual(c.goalGroup(a), "Your action")
        c.attention = [Attention(id: "approval", wireID: 1, method: "approval", params: [:], sessionID: worker, generation: 0)]
        XCTAssertEqual(c.goalGroup(a), "Your action")
        var ready = a; ready.completionEvidence = "Verified"; XCTAssertEqual(c.goalGroup(ready), "Your action")
        ready.status = "snoozed"; XCTAssertEqual(c.goalGroup(ready), "Snoozed")
        ready.status = "done"; XCTAssertEqual(c.goalGroup(ready), "Done"); XCTAssertFalse(c.needsHumanAction(ready))
    }
    @MainActor func testPriorityPutsActionsBeforeWorkingAndExternalWaitLast() throws {
        let (c, dir, manager, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let waiting = try c.updateGoal(managerID: manager, args: ["title": "External", "external_checks": [["condition": "Wait for result", "check_method": "Check status", "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))]]])
        let active = try c.updateGoal(managerID: manager, args: ["title": "Working"])
        let action = try c.updateGoal(managerID: manager, args: ["title": "Decision", "human_actions": ["Choose"]])
        try c.assignGoal(worker, goalID: active.id, managerID: manager, expectedRevision: 0)
        c.state.sessions[1].activity = "Running"; c.state.sessions[1].activeTurn = "live"
        XCTAssertEqual(c.prioritizedGoals.map(\.id), [action.id, active.id, waiting.id])
        XCTAssertEqual(c.goalGroup(waiting), "Waiting"); XCTAssertEqual(c.goalGroup(active), "Active")
        var mixed = waiting; mixed.id = active.id
        XCTAssertEqual(c.goalGroup(mixed), "Active", "Work continues while another condition waits")
        c.attention = [Attention(id: "approval", wireID: 1, method: "approval", params: [:], sessionID: worker, generation: 0)]
        XCTAssertEqual(c.goalGroup(active), "Your action"); XCTAssertTrue(c.needsHumanAction(active))
        c.state.sessions[1].archived = true
        XCTAssertFalse(c.needsHumanAction(active)); XCTAssertEqual(c.goalGroup(active), "Waiting")
    }

}
