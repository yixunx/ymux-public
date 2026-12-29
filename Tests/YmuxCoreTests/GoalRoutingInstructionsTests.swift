import XCTest
@testable import YmuxCore

final class GoalRoutingInstructionsTests: XCTestCase {
    @MainActor func testRoutingInstructionsReachOnlyTheGoalManagerAndSurviveRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-routing-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let routing = "Use the CVE project for CVE questions, and use xhigh effort for PR reviews."
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager"
        let goal = Goal(managerID: manager.id, title: "Review a PR")
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        lead.parentID = manager.id; lead.coordinatorGoalID = goal.id
        var sub = Session(projectID: "meta", title: "Middle manager", workspace: dir.path, manager: true); sub.threadID = "sub"; sub.parentID = manager.id
        do {
            let c = try Coordinator(directory: dir)
            c.state.sessions = [manager]
            XCTAssertFalse(Coordinator.instructions(for: manager, routing: c.routingInstructions(for: manager)).contains("routing_instructions"))
            try c.setGoalRoutingInstructions("  \n")
            XCTAssertNil(c.state.settings.goalRoutingInstructions)
            try c.setGoalRoutingInstructions(routing)
            XCTAssertThrowsError(try c.setGoalRoutingInstructions(String(repeating: "x", count: 32001)))
            c.state.sessions = []; try c.persist("test"); c.flushSaves()
        }
        let c = try Coordinator(directory: dir)
        XCTAssertEqual(c.state.settings.goalRoutingInstructions, routing)
        c.state.sessions = [manager, lead, sub]; c.state.goals = [goal]
        // Codex: a fresh thread (including the one a TUI /clear starts) and resume parameters carry routing in developerInstructions, not per-turn policy.
        let fresh = try Coordinator.terminalStartParameters(manager, requested: [:], model: "", effective: ["approvalPolicy": "on-request"], routing: c.routingInstructions(for: manager))
        XCTAssertTrue(string(fresh["developerInstructions"]).contains(routing))
        let resumed = Coordinator.resumeParameters(manager, routing: c.routingInstructions(for: manager))
        XCTAssertTrue(string(resumed["developerInstructions"]).contains(routing))
        let turn = c.turnParameters([:], session: manager)
        XCTAssertTrue(object(turn["additionalContext"]).keys.filter { $0.hasPrefix("ymux.session-policy") }.isEmpty)
        // Claude receives it via its system prompt context.
        XCTAssertTrue(c.claudeContext(manager).contains(routing))
        // Leads and middle managers don't route goals across projects.
        for other in [lead, sub] {
            XCTAssertEqual(c.routingInstructions(for: other), "")
            XCTAssertFalse(c.claudeContext(other).contains(routing))
        }
    }

    @MainActor func testChangedRoutingInstructionsInvalidateHeldPolicyForIdleRefresh() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-routing-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager"
        c.state.sessions = [manager]
        try c.setGoalRoutingInstructions("Prefer the notes project.")
        c.notePolicy(manager, threadID: "manager")
        XCTAssertTrue(c.threadHoldsPolicy(manager))
        try c.setGoalRoutingInstructions("Prefer the code project.")
        XCTAssertFalse(c.threadHoldsPolicy(manager))
        XCTAssertTrue(object(c.turnParameters([:], session: manager)["additionalContext"]).keys.filter { $0.hasPrefix("ymux.session-policy") }.isEmpty)
    }
}
