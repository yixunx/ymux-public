import XCTest
@testable import YmuxCore

final class GoalHierarchyTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-hierarchy-test-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var front = Session(projectID: "meta", title: "Front", workspace: root.path, manager: true); front.threadID = "front"
        var sub = Session(projectID: "meta", title: "Submanager", workspace: root.path, manager: true); sub.threadID = "sub"; sub.parentID = front.id
        c.state.sessions = [front, sub]
        let parent = try c.updateGoal(managerID: front.id, args: ["title": "Parent", "human_actions": ["Parent action"]])
        try c.assignGoal(sub.id, goalID: parent.id, managerID: front.id, expectedRevision: 0)
        return (c, root, front.id, sub.id, parent.id)
    }
    @MainActor func testCreateReceiptsIdentifyAutoParentAndUnassignedProject() throws {
        let (c, root, _, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        for value: Any? in [nil, NSNull(), "", " "] {
            var args: Object = ["title": "Child", "description": "Request"]
            args["goal_id"] = value
            let receipt = try XCTUnwrap(c.goalTool("ymux_update_goal", managerID: sub, args: args) as? Object)
            let child = try XCTUnwrap(c.state.goals?.first { $0.id == string(receipt["id"]) })
            XCTAssertEqual(receipt["goal_link"] as? String, child.discussionLink)
            XCTAssertEqual(receipt["parent_goal_id"] as? String, parent)
            XCTAssertEqual(receipt["project_assignment_needed"] as? Bool, true)
            XCTAssertNil(receipt["link_posted"]); XCTAssertNil(receipt["note"])
        }
    }
    @MainActor func testExplicitAssignmentCreatesReliableSubgoalWithoutInferringFromReportingTree() throws {
        let (c, root, front, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child"])
        XCTAssertEqual(child.parentGoalID, parent); XCTAssertEqual(child.parentLinkSource, "assigned_goal")
        XCTAssertEqual(c.goalRoots.map(\.id), [parent]); XCTAssertEqual(c.goalRootID(child.id), parent)
        c.state.goals?[0].humanActions = []; c.state.goals?[0].reviewState = "none"
        XCTAssertNil(c.goalAttentionKind(c.state.goals![0]), "Unfinished subgoals are a valid parent next step")
        c.state.sessions[1].goalID = nil
        let independent = try c.updateGoal(managerID: sub, args: ["title": "Independent"])
        XCTAssertNil(independent.parentGoalID); XCTAssertEqual(independent.parentLinkSource, "explicit")
        XCTAssertTrue(c.goalRoots.contains { $0.id == independent.id })
        XCTAssertEqual(c.state.sessions[1].parentID, front)
    }
    @MainActor func testLegacyAndInvalidRelationshipsRemainVisibleAndRoundTrip() throws {
        let (c, root, _, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let legacy = Goal(managerID: sub, title: "Unclassified legacy")
        c.state.goals?.append(legacy)
        XCTAssertNil(legacy.parentGoalID); XCTAssertNil(legacy.parentLinkSource)
        XCTAssertTrue(c.goalRoots.contains { $0.id == legacy.id })
        c.state.goals?[1].parentGoalID = "missing"
        XCTAssertTrue(c.goalRoots.contains { $0.id == legacy.id }); XCTAssertFalse(c.goalIsEffectivelyActive(c.state.goals![1]))
        c.state.goals?[1].parentGoalID = parent; c.state.goals?[0].parentGoalID = legacy.id
        XCTAssertEqual(c.goalRoots.count, 2); XCTAssertTrue(c.goalDescendants(parent).isEmpty)
        let decoded = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertEqual(decoded.goals![1].parentGoalID, parent)
    }
    @MainActor func testCycleMissingParentStaleRevisionAndForeignScopeAreRejected() throws {
        let (c, root, front, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child"])
        let unrelated = try c.updateGoal(managerID: front, args: ["title": "Unrelated"])
        XCTAssertThrowsError(try c.setGoalParent(parent, parentID: child.id, expectedRevision: c.state.goals![0].revision))
        XCTAssertThrowsError(try c.setGoalParent(child.id, parentID: "missing", expectedRevision: child.revision))
        XCTAssertThrowsError(try c.setGoalParent(child.id, parentID: nil, expectedRevision: -1))
        XCTAssertThrowsError(try c.setGoalParent(child.id, parentID: nil, expectedRevision: child.revision, caller: sub))
        XCTAssertThrowsError(try c.setGoalParent(child.id, parentID: unrelated.id, expectedRevision: child.revision, caller: sub))
        XCTAssertThrowsError(try c.updateGoal(managerID: sub, args: ["title": "Escape", "parent_goal_id": unrelated.id]))
        XCTAssertThrowsError(try c.updateGoal(managerID: front, args: ["title": "Malformed", "parent_goal_id": 42]))
        XCTAssertThrowsError(try c.updateGoal(managerID: sub, args: ["goal_id": child.id, "expected_revision": child.revision, "parent_goal_id": ""]))
        XCTAssertEqual(c.state.goals![1].parentGoalID, parent)
    }
    @MainActor func testRecursiveActionsRouteToOriginalChildWithoutCopies() throws {
        let (c, root, _, sub, parentID) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child", "human_actions": ["Same action"]])
        let grandchild = try c.updateGoal(managerID: sub, args: ["title": "Grandchild", "human_actions": ["Same action"]])
        try c.setGoalParent(grandchild.id, parentID: child.id, expectedRevision: grandchild.revision)
        let parent = c.state.goals!.first { $0.id == parentID }!
        let actions = c.goalActionSources(parent)
        XCTAssertEqual(actions.count, 3); XCTAssertEqual(Set(actions.map(\.id)).count, 3)
        try c.replyToHumanAction(grandchild.id, action: "Same action", text: "Clarify the last step")
        XCTAssertEqual(c.state.supervisorUpdates!.last!.goalID, grandchild.id)
        XCTAssertEqual(c.state.supervisorUpdates!.last!.managerID, sub)
        XCTAssertEqual(c.state.goals!.first { $0.id == child.id }!.humanActions, ["Same action"])
        XCTAssertEqual(c.state.goals!.first { $0.id == parentID }!.humanActions, ["Parent action"])
        XCTAssertEqual(c.goalActionSources(c.state.goals![0]).count, 2)
        try c.completeHumanAction(child.id, action: "Same action")
        XCTAssertEqual(c.goalActionSources(c.state.goals![0]).count, 1)
        XCTAssertEqual(c.state.supervisorUpdates!.count, 2)
    }
    @MainActor func testLiveRequestsRollUpAndUnassignedRequestsStayVisible() throws {
        let (c, root, _, sub, parentID) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child"])
        var worker = Session(projectID: "meta", title: "Child worker", workspace: root.path); worker.goalID = child.id; worker.parentID = sub
        let unassigned = Session(projectID: "meta", title: "Unassigned", workspace: root.path)
        c.state.sessions += [worker, unassigned]
        c.attention = [Attention(id: "a", wireID: 1, method: "approval", params: [:], sessionID: worker.id, generation: 0), Attention(id: "b", wireID: 2, method: "question", params: [:], sessionID: unassigned.id, generation: 0)]
        c.state.goals?[0].humanActions = []
        let parent = c.state.goals!.first { $0.id == parentID }!
        XCTAssertEqual(c.goalInputSessions(parent).map(\.id), [worker.id]); XCTAssertTrue(c.needsHumanAction(parent))
        XCTAssertEqual(c.unfiledInputSessions.map(\.id), [unassigned.id])
        try c.setGoalStatus(parentID, status: "snoozed", until: Date().addingTimeInterval(600))
        XCTAssertEqual(c.goalInputSessions(c.state.goals![0]).map(\.id), [worker.id])
    }
    @MainActor func testParentSnoozeBlocksNewDispatchAndHoldsFeedbackWithoutOverwritingChildSnooze() async throws {
        let (c, root, _, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child", "human_actions": ["Review"]])
        let sibling = try c.updateGoal(managerID: sub, args: ["title": "Own snooze"])
        var worker = Session(projectID: "meta", title: "Worker", workspace: root.path); worker.parentID = sub; worker.goalID = child.id; worker.threadID = "worker"
        c.state.sessions.append(worker)
        try c.setGoalStatus(sibling.id, status: "snoozed", until: now.addingTimeInterval(200), now: now)
        try c.setGoalStatus(parent, status: "snoozed", until: now.addingTimeInterval(100), now: now)
        XCTAssertEqual(c.state.goals!.first { $0.id == child.id }!.status, "active")
        XCTAssertEqual(c.state.goals!.first { $0.id == sibling.id }!.snoozedUntil, now.addingTimeInterval(200))
        try c.sendGoalMessage(child.id, text: "Held until the ancestor resumes")
        XCTAssertTrue((c.inboxResult(sub)["messages"] as! [Object]).isEmpty)
        do { try await c.send(worker.id, text: "Do work", caller: "manager:" + sub); XCTFail("Ancestor pause must block dispatch") } catch { XCTAssertTrue(error.localizedDescription.contains("ancestor")) }
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertThrowsError(try c.assignGoal(worker.id, goalID: child.id, managerID: sub, expectedRevision: 0))
        try c.reconcileGoals(now: now.addingTimeInterval(150))
        XCTAssertEqual(c.state.goals!.first { $0.id == sibling.id }!.status, "snoozed")
        XCTAssertEqual(c.state.goals!.first { $0.id == sibling.id }!.snoozedUntil, now.addingTimeInterval(200))
        XCTAssertEqual((c.inboxResult(sub)["messages"] as! [Object]).count, 1)
        XCTAssertTrue(c.goalIsEffectivelyActive(c.state.goals!.first { $0.id == child.id }!))
        try c.reconcileGoals(now: now.addingTimeInterval(250))
        XCTAssertEqual(c.state.goals!.first { $0.id == sibling.id }!.status, "active")
    }
    @MainActor func testParentCompletionAndReopenGuardsCoverBothHumanAndManagerPaths() throws {
        let (c, root, front, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child"])
        XCTAssertThrowsError(try c.setGoalStatus(parent, status: "done"))
        XCTAssertThrowsError(try c.updateGoal(managerID: front, args: ["goal_id": parent, "expected_revision": c.state.goals![0].revision, "status": "done", "completion_evidence": "Too early", "human_actions": []]))
        _ = try c.updateGoal(managerID: sub, args: ["goal_id": child.id, "expected_revision": child.revision, "status": "done", "completion_evidence": "Child verified"])
        XCTAssertThrowsError(try c.updateGoal(managerID: front, args: ["goal_id": parent, "expected_revision": c.state.goals![0].revision, "status": "done", "completion_evidence": "All subgoals complete", "human_actions": []]))
        try c.setGoalStatus(parent, status: "done")
        XCTAssertThrowsError(try c.setGoalStatus(child.id, status: "active"))
        try c.setGoalStatus(parent, status: "active"); try c.setGoalStatus(child.id, status: "active")
        XCTAssertTrue(c.goalIsEffectivelyActive(c.state.goals!.first { $0.id == child.id }!))
    }
    @MainActor func testHumanPromotionChangesOnlyGoalRelationshipAndNotSessionAssignment() throws {
        let (c, root, _, sub, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child"])
        let previousParentRevision = c.state.goals![0].revision
        try c.setGoalParent(child.id, parentID: nil, expectedRevision: child.revision)
        let changed = c.state.goals!.first { $0.id == child.id }!
        XCTAssertNil(changed.parentGoalID); XCTAssertEqual(changed.parentLinkSource, "human"); XCTAssertEqual(changed.managerID, sub)
        XCTAssertEqual(c.state.sessions[1].goalID, parent); XCTAssertGreaterThan(c.state.goals![0].revision, previousParentRevision)
        XCTAssertTrue(c.goalRoots.contains { $0.id == child.id })
    }
    @MainActor func testResumeWakesWaitingDescendantAndPromotedGoalRemainsIndependentOfSessionTree() async throws {
        let (c, root, _, sub, parent) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let child = try c.updateGoal(managerID: sub, args: ["title": "Child"])
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try c.setGoalStatus(parent, status: "snoozed", until: Date().addingTimeInterval(600))
        try c.sendGoalMessage(child.id, text: "Held feedback")
        let waiter = Task { await c.waitForInbox(sub, timeout: 3) }
        for _ in 0..<100 where !c.waitingSessionIDs.contains(sub) { await Task.yield() }
        XCTAssertTrue(c.waitingSessionIDs.contains(sub))
        try c.setGoalStatus(parent, status: "active")
        let result = await waiter.value
        XCTAssertEqual(result["reason"] as? String, "updates")
        XCTAssertEqual((result["messages"] as! [Object]).count, 1)
        try c.setGoalParent(child.id, parentID: nil, expectedRevision: c.state.goals!.first { $0.id == child.id }!.revision)
        try c.setGoalStatus(parent, status: "snoozed", until: Date().addingTimeInterval(600))
        XCTAssertTrue(c.goalIsEffectivelyActive(c.state.goals!.first { $0.id == child.id }!))
        XCTAssertNoThrow(try c.validateCoordinatorDispatch(c.state.sessions[1]))
        let nested = try c.updateGoal(managerID: sub, args: ["title": "Nested independent", "parent_goal_id": child.id])
        XCTAssertEqual(nested.parentGoalID, child.id)
        XCTAssertEqual(c.state.sessions[1].goalID, parent)
    }

    @MainActor func testCatalogProjectionAndIndexInvalidationStayResponsive() throws {
        let (c, root, front, _, parent) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var goals = c.state.goals!
        for i in 0..<500 {
            var goal = Goal(managerID: front, title: "Catalog \(i)"); goal.humanActions = ["Review"]
            if i < 25 { goal.parentGoalID = parent }
            goals.append(goal)
        }
        c.state.goals = goals
        let start = Date()
        for _ in 0..<10 { XCTAssertEqual(c.goalRoots.count, 476); XCTAssertEqual(c.goalActionSources(c.state.goals![0]).count, 26) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "UI projection must not repeatedly rescan/sort the entire graph per node")
        c.state.goals?[1].parentGoalID = nil
        XCTAssertEqual(c.goalRoots.count, 477)
        c.state.goals?[1].humanActions = ["Changed"]
        XCTAssertEqual(c.orderedGoals.first { $0.id == goals[1].id }!.humanActions, ["Changed"])
        var worker = Session(projectID: "meta", title: "Worker", workspace: root.path); worker.goalID = parent
        c.state.sessions.append(worker)
        XCTAssertTrue(c.goalWorkers(parent).contains { $0.id == worker.id })
        c.state.sessions[c.state.sessions.count - 1].archived = true
        XCTAssertTrue(c.goalWorkers(parent).first { $0.id == worker.id }!.archived)
    }

}
