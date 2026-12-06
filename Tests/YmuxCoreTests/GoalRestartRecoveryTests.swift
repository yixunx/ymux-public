import XCTest
@testable import YmuxCore

final class GoalRestartRecoveryTests: XCTestCase {
    @MainActor private func fixture(_ root: URL) throws -> Coordinator {
        let c = try Coordinator(directory: root)
        var owner = Session(projectID: root.path, title: "Owner", workspace: root.path, manager: true, readOnly: true)
        owner.threadID = "owner-thread"; owner.intent = "Continue this goal"; owner.lastOutcome = "interrupted"
        owner.reportedTurnID = "interrupted-turn"
        var goal = Goal(managerID: owner.id, title: "Interrupted work")
        goal.automaticOwner = true; goal.projectIDs = [root.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        goal.repairRequested = true; goal.reviewState = "none"; goal.reviewGeneration = 1
        // It arrived in the turn that was interrupted.
        var event = GoalReviewEvent(reason: "Original work", generation: 1, observedRevision: 0)
        event.delivery = "delivered"; event.turnID = "interrupted-turn"; goal.reviewEvents = [event]
        c.state.sessions = [owner]; c.initializeLedger(&goal); c.state.goals = [goal]
        return c
    }
    private func thread(_ outcome: String = "interrupted", status: String = "idle") -> Object {
        ["id": "owner-thread", "status": ["type": status], "turns": [["id": "interrupted-turn", "status": outcome, "items": []]]]
    }

    @MainActor func testRestartInspectsInterruptedTurnAndQueuesExactlyOneContinuation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restart-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do { let c = try fixture(root); try c.persist() }
        let c = try Coordinator(directory: root)
        let owner = c.state.sessions[0].id
        let peer = try WebSocketFixture(resumedThread: thread())
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        XCTAssertEqual(c.state.sessions[0].activity, "Unknown")
        try await c.refresh(owner)
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.goals![0].reviewEvents!.first!.delivery, "consumed")
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 2)
        for _ in 0..<3 { try await c.refresh(owner); try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 2)
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.count, 1)
        XCTAssertEqual(c.state.sessions[0].threadID, "owner-thread")
    }

    @MainActor func testRecoveryMarkerSurvivesAnotherAppRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restart-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let c = try fixture(root); let peer = try WebSocketFixture(resumedThread: thread())
            defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            try await c.refresh(c.state.sessions[0].id)
        }
        let c = try Coordinator(directory: root); let peer = try WebSocketFixture(resumedThread: thread())
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        XCTAssertEqual(c.state.goals![0].recoveredInterruptionTurnID, "interrupted-turn")
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.refresh(c.state.sessions[0].id)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 2)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.count, 1)
    }

    @MainActor func testSpentRepairRecoversWithoutRearmingCompletedReviewLoop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restart-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try fixture(root)
        c.state.goals?[0].reviewState = "none"; c.state.goals?[0].reviewEvents = []
        let peer = try WebSocketFixture(resumedThread: thread())
        defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.refresh(c.state.sessions[0].id)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 2)
        try await c.deliverGoalReviews()
        c.client.onNotification?("turn/completed", ["threadId": "owner-thread", "turn": ["id": "fixture-turn", "status": "completed"]])
        for _ in 0..<8 { try c.reconcileGoals() }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 2, "Completed review must not reset the missing-step latch")
    }

    @MainActor func testProviderRunningOrCompletedStateOverridesCachedInterruption() async throws {
        for (outcome, status) in [("inProgress", "active"), ("completed", "idle")] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restart-test-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let c = try fixture(root); let peer = try WebSocketFixture(resumedThread: thread(outcome, status: status))
            defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            try await c.refresh(c.state.sessions[0].id)
            XCTAssertEqual(c.state.goals![0].reviewGeneration, 1)
            XCTAssertTrue(c.state.receipts.isEmpty)
            if status == "active" { XCTAssertEqual(c.state.sessions[0].activeTurn, "interrupted-turn") }
        }
    }

    @MainActor func testHeldGoalsAndUnboundDispatchRemainHeld() async throws {
        for variant in ["human", "external", "snoozed", "done", "unbound", "stale-owner", "uncertain-feedback"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restart-test-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let c = try fixture(root)
            switch variant {
            case "human", "external": c.state.goals?[0].workState = variant
            case "snoozed", "done": c.state.goals?[0].status = variant
            case "unbound": c.state.goals?[0].reviewEvents?[0].turnID = nil
            case "stale-owner": c.state.goals?[0].coordinatorGeneration = 2
            default:
                var feedback = SupervisorUpdate(sourceID: "human", managerID: c.state.sessions[0].id, kind: "Goal message", detail: "Unknown steering")
                feedback.goalID = c.state.goals![0].id; feedback.delivery = "sending"; c.state.supervisorUpdates = [feedback]
            }
            let peer = try WebSocketFixture(resumedThread: thread())
            defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            try await c.refresh(c.state.sessions[0].id)
            XCTAssertEqual(c.state.goals![0].reviewGeneration, 1, variant)
            XCTAssertTrue(c.state.receipts.isEmpty, variant)
        }
    }
}
