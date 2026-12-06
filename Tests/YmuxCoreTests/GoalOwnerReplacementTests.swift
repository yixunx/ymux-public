import XCTest
@testable import YmuxCore

/// A manager can replace a goal's lead with a new conversation (#152).
final class GoalOwnerReplacementTests: XCTestCase {
    let low = ModelChoice(provider: .codex, model: "c1", effort: "low"), high = ModelChoice(provider: .codex, model: "c1", effort: "high")
    @MainActor private func fixture() throws -> (Coordinator, URL, Project) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-owner-replacement-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/alpha"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]])
        c.state.settings.allowedModels = [low, high]
        return (c, root, c.projects.first { $0.name == "alpha" }!)
    }
    @MainActor private func settleScheduling() async { for _ in 0..<10 { await Task.yield() } }

    @MainActor func testReplacingIdleLeadKeepsHumanWaitReportsAndDiscussion() async throws {
        let (c, root, alpha) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Waiting", detail: "Keep me", projectIDs: [alpha.id], modelChoice: low); await settleScheduling()
        // The new lead's thread/start waits at this gate, so the state in between can be checked.
        let gate = root.appendingPathComponent("start-gate"); try Data().write(to: gate)
        let peer = try WebSocketFixture(threadLifecycle: true, startGate: gate); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let old = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        c.state.goals?[0].workState = "human"; c.state.goals?[0].humanActions = ["Choose a date"]; c.state.goals?[0].reviewState = "none"
        var worker = Session(projectID: alpha.id, title: "Existing work", workspace: alpha.path)
        worker.threadID = "worker"; worker.goalID = goal.id; worker.parentID = old.id; c.state.sessions.append(worker)
        let ledger = c.goalLedger(goal.id).count, receipts = c.state.receipts.count

        XCTAssertThrowsError(try c.replaceGoalOwner(goal.id, expectedRevision: c.state.goals![0].revision - 1))
        XCTAssertThrowsError(try c.replaceGoalOwner(goal.id, expectedRevision: c.state.goals![0].revision, caller: old.id))
        XCTAssertThrowsError(try c.validateCoordinatorTool(old, name: "ymux_replace_goal_owner", args: ["goal_id": goal.id]))
        var front = Session(projectID: alpha.id, title: "Goal manager", workspace: alpha.path, manager: true); front.threadID = "front"
        c.state.sessions.append(front)
        try FileManager.default.removeItem(at: gate)
        let response = await c.executeTool(id: 1, params: ["threadId": "front", "callId": "replace-1", "tool": "ymux_replace_goal_owner",
            "arguments": ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "provider": "codex", "model": "c1", "effort": "high"]])
        XCTAssertEqual(response["success"] as? Bool, true, "\(response)")
        XCTAssertNil(c.goalOwner(c.state.goals![0]))
        XCTAssertThrowsError(try c.replaceGoalOwner(goal.id, expectedRevision: c.state.goals![0].revision))
        XCTAssertThrowsError(try c.validateGoalSessionProject(old))
        // The tool scheduled the replacement itself; it finishes once the new thread starts.
        let scheduled = try XCTUnwrap(c.goalWorkTasks[goal.id])
        try Data().write(to: gate)
        await scheduled.value
        try await c.deliverGoalReviews()

        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, old.id); XCTAssertEqual(owner.projectID, alpha.id); XCTAssertEqual(owner.modelChoice, high)
        XCTAssertEqual(owner.coordinatorGeneration, (old.coordinatorGeneration ?? 0) + 1)
        XCTAssertTrue(c.state.sessions.first { $0.id == old.id }!.archived)
        XCTAssertEqual(c.state.sessions.first { $0.id == old.id }?.replacedReason, "a manager asked for a new lead", "#314: the old lead keeps why")
        XCTAssertEqual(c.state.sessions.first { $0.id == worker.id }?.parentID, owner.id)
        XCTAssertEqual(c.state.goals![0].workState, "human"); XCTAssertEqual(c.state.goals![0].humanActions, ["Choose a date"])
        XCTAssertNil(c.state.goals![0].ownerReplacementGeneration); XCTAssertNil(c.state.goals![0].ownerReplacementModelChoice)
        XCTAssertEqual(c.goalLedger(goal.id).count, ledger)
        XCTAssertEqual(c.state.receipts.count, receipts, "A waiting goal's new lead gets no turn until there is work")
        XCTAssertEqual(c.state.sessions.filter { $0.coordinatorGoalID == goal.id && !$0.archived }.count, 1)
    }

    @MainActor func testRunningLeadFinishesItsTurnBeforeReplacementAndKeepsItsModel() async throws {
        let (c, root, alpha) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Running", detail: "", projectIDs: [alpha.id], modelChoice: low); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let old = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "old-turn"; c.state.goals?[0].reviewState = "none"
        try c.replaceGoalOwner(goal.id, expectedRevision: c.state.goals![0].revision)
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.state.sessions.count, 1); XCTAssertEqual(c.state.sessions[0].activeTurn, "old-turn")
        XCTAssertThrowsError(try c.validateCoordinatorTool(old, name: "ymux_start_worker", args: ["goal_id": goal.id])) { error in
            XCTAssertTrue(error.localizedDescription.contains("replacing you"), error.localizedDescription)
        }
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        try await c.ensureGoalOwner(goal.id)
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, old.id); XCTAssertEqual(owner.modelChoice, low)
    }

    @MainActor func testDisconnectedClaudeLeadCountsAsSettledButUnknownCodexLeadDoesNot() async throws {
        let (c, root, alpha) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Disconnected", detail: "", projectIDs: [alpha.id], modelChoice: low); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let old = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        c.state.sessions[0].activity = "Unknown"; c.state.goals?[0].reviewState = "none"
        try c.replaceGoalOwner(goal.id, expectedRevision: c.state.goals![0].revision, modelChoice: high)
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.state.sessions.count, 1, "An unknown Codex lead may still be working")
        XCTAssertNotNil(c.state.goals![0].ownerSetupError)
        // The same lead as a Claude terminal that exited between turns has nothing left running.
        c.state.sessions[0].modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low")
        c.claudeReady.insert(old.id)
        try await c.ensureGoalOwner(goal.id); XCTAssertEqual(c.state.sessions.count, 1)
        c.claudeReady.remove(old.id)
        try await c.ensureGoalOwner(goal.id)
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, old.id); XCTAssertEqual(owner.provider, .codex); XCTAssertEqual(owner.modelChoice, high)
        XCTAssertTrue(c.state.sessions.first { $0.id == old.id }!.archived)
    }
}
