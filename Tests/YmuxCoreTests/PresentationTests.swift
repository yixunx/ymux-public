import XCTest
@testable import YmuxCore

final class PresentationTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-presentation-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "p", title: "Manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        c.state.sessions = [manager]
        return (c, dir, manager.id)
    }
    @MainActor private func update(_ c: Coordinator, _ manager: String, _ goal: Goal, _ args: [String: Any]) throws {
        var a = args; a["goal_id"] = goal.id; a["expected_revision"] = c.state.goals!.first { $0.id == goal.id }!.revision
        _ = try c.updateGoal(managerID: manager, args: a)
    }
    @MainActor private func current(_ c: Coordinator, _ goal: Goal) -> Goal { c.state.goals!.first { $0.id == goal.id }! }

    @MainActor func testGoalPhasesUseOneVocabulary() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let asks = try c.updateGoal(managerID: manager, args: ["title": "Asks"])
        try update(c, manager, asks, ["work_state": "human", "human_actions": ["Review the fix", "Pick a release"]])
        XCTAssertEqual(c.phase(of: current(c, asks)), .needsYou)
        XCTAssertEqual(c.needsYouCount(current(c, asks)), 2)

        let external = try c.updateGoal(managerID: manager, args: ["title": "External"])
        try update(c, manager, external, ["work_state": "external", "external_checks": [["condition": "Export lands", "check_method": "List the bucket", "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))]]])
        XCTAssertEqual(c.phase(of: current(c, external)), .waiting)

        let idle = try c.updateGoal(managerID: manager, args: ["title": "Idle"])
        XCTAssertEqual(c.phase(of: current(c, idle)), .idle)
        XCTAssertEqual(c.needsYouCount(current(c, idle)), 0)

        let running = try c.updateGoal(managerID: manager, args: ["title": "Running"])
        var worker = Session(projectID: "p", title: "Worker", workspace: dir.path)
        worker.goalID = running.id; worker.activity = "Running"; worker.activeTurn = "turn"
        c.state.sessions.append(worker)
        XCTAssertEqual(c.phase(of: current(c, running)), .working)

        try c.setGoalStatus(idle.id, status: "snoozed", until: Date().addingTimeInterval(86400))
        XCTAssertEqual(c.phase(of: current(c, idle)), .snoozed)
        try c.setGoalStatus(idle.id, status: "done")
        XCTAssertEqual(c.phase(of: current(c, idle)), .done)
        XCTAssertEqual(GoalPhase.allCases.sorted().first, .needsYou)
    }

    @MainActor func testNeedsYouGoalReportsRunningWork() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Two asks"])
        try update(c, manager, goal, ["work_state": "human", "human_actions": ["Review the fix", "Pick a release"]])
        XCTAssertEqual(c.phase(of: current(c, goal)), .needsYou)
        XCTAssertFalse(c.goalHasRunningWork(current(c, goal)))

        var worker = Session(projectID: "p", title: "Worker", workspace: dir.path)
        worker.goalID = goal.id; worker.activity = "Running"; worker.activeTurn = "turn"
        c.state.sessions.append(worker)
        XCTAssertEqual(c.phase(of: current(c, goal)), .needsYou)
        XCTAssertEqual(c.needsYouCount(current(c, goal)), 2)
        XCTAssertTrue(c.goalHasRunningWork(current(c, goal)))

        let index = c.state.sessions.firstIndex { $0.id == worker.id }!
        c.state.sessions[index].activity = "Idle"; c.state.sessions[index].activeTurn = nil
        XCTAssertFalse(c.goalHasRunningWork(current(c, goal)))
        c.waitingSessionIDs = [worker.id]
        XCTAssertTrue(c.goalHasRunningWork(current(c, goal)))
    }

    @MainActor func testAgentPhasesAndNames() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        var running = Session(projectID: "p", title: "Bisect", workspace: dir.path); running.activity = "Running"
        var idle = Session(projectID: "p", title: "Review", workspace: dir.path); idle.activity = "Idle"
        var archived = Session(projectID: "p", title: "Old", workspace: dir.path); archived.archived = true
        var unknown = Session(projectID: "p", title: "Lost", workspace: dir.path); unknown.activity = "Unknown"
        var lead = Session(projectID: "p", title: "Owner · Something", workspace: dir.path, manager: true); lead.coordinatorGoalID = "goal"
        c.state.sessions += [running, idle, archived, unknown, lead]
        XCTAssertEqual(c.phase(of: running), .running)
        XCTAssertEqual(c.phase(of: idle), .idle)
        XCTAssertEqual(c.phase(of: archived), .archived)
        XCTAssertEqual(c.phase(of: unknown), .unknown)
        c.waitingSessionIDs = [idle.id]
        XCTAssertEqual(c.phase(of: idle), .waiting)
        XCTAssertEqual(c.agentName(lead), "Lead agent")
        XCTAssertEqual(c.agentName(c.state.sessions.first { $0.id == manager }!), "Goal manager")
        XCTAssertEqual(c.agentName(running), "Bisect")
    }

    @MainActor func testAttentionNoteIsShortAndNeverClaimsAHumanAction() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Stalled"])
        XCTAssertEqual(c.attentionNote(current(c, goal)), "The lead agent hasn't recorded a next step.")
        XCTAssertNotEqual(c.phase(of: current(c, goal)), .needsYou)
    }
}
