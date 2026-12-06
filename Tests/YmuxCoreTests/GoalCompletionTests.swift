import XCTest
@testable import YmuxCore

final class GoalCompletionTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-complete-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true); manager.threadID = "manager"
        c.state.sessions = [manager]
        return (c, dir, manager.id)
    }
    @MainActor func testSubgoalCompletionPreservesArtifactsAndDefersBusyWorkerCleanup() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Parent"])
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Ship", "parent_goal_id": parent.id, "artifacts": [["title": "Result", "url": "https://example.com/result"]]])
        var idle = Session(projectID: "work", title: "Idle", workspace: dir.path); idle.parentID = manager; idle.goalID = goal.id; idle.threadID = "idle"
        var busy = idle; busy.id = "busy"; busy.activity = "Running"; busy.activeTurn = "turn"
        c.state.sessions += [idle, busy]
        let now = Date(timeIntervalSince1970: 1000)
        let done = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "status": "done", "completion_evidence": "Verified result"], now: now)
        XCTAssertEqual(done.status, "done"); XCTAssertEqual(done.completedAt, now); XCTAssertEqual(done.artifacts, goal.artifacts)
        XCTAssertEqual(done.reviewState, "none"); XCTAssertTrue(c.state.sessions[1].archived); XCTAssertFalse(c.state.sessions[2].archived)
        XCTAssertEqual(c.state.sessions[2].goalArchiveRevision, busy.revision)
        XCTAssertNotNil(c.goalInfo(done)["completed_at"] as? String)
    }
    @MainActor func testCompletionRequiresOwnershipRevisionEvidenceAndReconciledUserFeedback() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Parent"])
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Ship", "parent_goal_id": parent.id, "human_actions": ["Review"]])
        let other = Session(projectID: "meta", title: "Other", workspace: dir.path, manager: true); c.state.sessions.append(other)
        let base: Object = ["goal_id": goal.id, "expected_revision": goal.revision, "status": "done"]
        XCTAssertThrowsError(try c.updateGoal(managerID: other.id, args: base))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: base))
        var withEvidence = base; withEvidence["completion_evidence"] = "Done"
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: withEvidence))
        try c.replyToHumanAction(goal.id, action: "Review", text: "Please clarify")
        withEvidence["human_actions"] = [String]()
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: withEvidence))
        withEvidence["expected_revision"] = c.state.goals!.first { $0.id == goal.id }!.revision
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: withEvidence))
        try c.acknowledgeInbox(manager, ids: c.state.supervisorUpdates!.map(\.id))
        let done = try c.updateGoal(managerID: manager, args: withEvidence)
        XCTAssertEqual(done.status, "done")
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": done.revision, "status": "active"]))
        try c.setGoalStatus(goal.id, status: "active")
        try c.setGoalStatus(goal.id, status: "snoozed", until: Date().addingTimeInterval(600))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": c.state.goals!.first { $0.id == goal.id }!.revision, "status": "done", "completion_evidence": "Done"]))
    }
    @MainActor func testDoneOrderingUsesCompletionTimeAcrossRenamesReorderAndReopen() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try c.updateGoal(managerID: manager, args: ["title": "Z first"]), b = try c.updateGoal(managerID: manager, args: ["title": "A second"])
        try c.setGoalStatus(b.id, status: "done", now: Date(timeIntervalSince1970: 2000))
        try c.setGoalStatus(a.id, status: "done", now: Date(timeIntervalSince1970: 1000))
        try c.renameGoal(a.id, title: "Renamed later", expectedRevision: c.state.goals![0].revision)
        try c.moveGoal(a.id, direction: -1, among: [b.id, a.id])
        XCTAssertEqual(c.orderedGoals.map(\.id), [b.id, a.id])
        try c.setGoalStatus(a.id, status: "active"); XCTAssertNil(c.state.goals![0].completedAt)
        try c.setGoalStatus(a.id, status: "done", now: Date(timeIntervalSince1970: 3000))
        XCTAssertEqual(c.orderedGoals.map(\.id), [a.id, b.id])
        try c.setGoalStatus(b.id, status: "done", now: Date(timeIntervalSince1970: 4000))
        XCTAssertEqual(c.orderedGoals.map(\.id), [a.id, b.id], "Repeated status writes retain the original completion time")
    }
    @MainActor func testCompletionTimestampPersistsAndLegacyDoneGoalsRemainVisible() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-complete-disk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var owner: Coordinator? = try Coordinator(directory: dir)
        let manager = Session(projectID: "meta", title: "Manager", workspace: dir.path, manager: true); owner!.state.sessions = [manager]
        var legacy = Goal(managerID: manager.id, title: "Legacy"); legacy.status = "done"; legacy.updatedAt = Date(timeIntervalSince1970: 1000)
        XCTAssertNil(try JSONDecoder().decode(Goal.self, from: JSONEncoder().encode(legacy)).completedAt)
        owner!.initializeLedger(&legacy); owner!.state.goals = [legacy]
        let goal = try owner!.updateGoal(managerID: manager.id, args: ["title": "New", "completion_evidence": "Verified"])
        try owner!.setGoalStatus(goal.id, status: "done", now: Date(timeIntervalSince1970: 2000))
        let done = owner!.state.goals!.last!
        owner = nil
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.orderedGoals.map(\.id), [done.id, legacy.id])
        XCTAssertEqual(restored.state.goals?.last?.completedAt, done.completedAt)
    }
}
