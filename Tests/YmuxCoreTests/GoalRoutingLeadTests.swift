import XCTest
@testable import YmuxCore

/// #215: a goal created with New goal → Any project is routed by its own lead, so
/// that lead gets the user's routing instructions (#157) until the goal has a
/// project, and can choose the model of the lead that replaces it there.
final class GoalRoutingLeadTests: XCTestCase {
    let low = ModelChoice(provider: .codex, model: "c1", effort: "low"), high = ModelChoice(provider: .codex, model: "c1", effort: "high")
    let routing = "Use the alpha project for UI work, with c1 at high effort."

    @MainActor func testRoutingLeadGetsInstructionsAndChoosesItsReplacementsModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-routing-lead-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["0_meta", "alpha"] { try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        defer { c.client.disconnect() }
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]])
        c.state.settings.allowedModels = [low, high]
        let meta = c.projects.first { $0.name == "0_meta" }!, alpha = c.projects.first { $0.name == "alpha" }!
        c.state.settings.metaProject = meta.id
        try c.setGoalRoutingInstructions(routing)

        let goal = try c.createGoal(title: "Polish the sidebar", detail: "UI work", projectIDs: [], modelChoice: low)
        for _ in 0..<10 { await Task.yield() }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let lead = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(lead.projectID, meta.id, "an unrouted goal's lead starts in the meta project")

        // The routing lead is told to read them, and the guide has them, worded for choosing this
        // goal's project and next lead (#464).
        XCTAssertEqual(c.routingInstructions(for: lead), "")
        let text = c.currentInstructions(lead)
        XCTAssertTrue(text.contains("Read ymux_guide with topic goal_routing before you choose or create its project"), text)
        XCTAssertFalse(text.contains(routing))
        let read = await c.executeTool(id: 1, params: ["threadId": lead.threadID, "callId": "guide", "tool": "ymux_guide", "arguments": ["topic": "goal_routing"]])
        let guide = string((read["contentItems"] as? [Object])?.first?["text"])
        XCTAssertTrue(guide.contains("<routing_instructions>") && guide.contains(routing), guide)
        XCTAssertTrue(guide.contains("pass any provider") && guide.contains("leaves out projects the user archived"), guide)
        // Owners register the user's links (#263) in both providers' prompts, and don't prune them as "obsolete".
        for prompt in [text, c.claudeContext(lead)] {
            XCTAssertTrue(prompt.contains("Register each relevant link the user gives you"), prompt)
            XCTAssertTrue(prompt.contains("Keep user-given links after the work is done; use remove_artifacts only for an entry that is wrong or replaced"), prompt)
            XCTAssertTrue(prompt.contains("Skip example and unrelated links") && prompt.contains("Never invent links"), prompt)
            XCTAssertFalse(prompt.contains("remove obsolete entries"), prompt)
        }
        XCTAssertTrue(Coordinator.managerInstructions.contains("relevant links the user gives you"))

        func update(_ args: Object) async -> Object {
            c.state.supervisorUpdates = []
            var a = args; a["goal_id"] = goal.id; a["expected_revision"] = c.state.goals![0].revision
            return await c.executeTool(id: 1, params: ["threadId": lead.threadID, "callId": UUID().uuidString, "tool": "ymux_update_goal", "arguments": a])
        }
        func failure(_ r: Object) -> String { (r["contentItems"] as? [Object])?.compactMap { $0["text"] as? String }.joined() ?? "" }
        // A model without a project change, or with a project that keeps the lead where it is, is refused.
        var r = await update(["provider": "codex", "model": "c1", "effort": "high"])
        XCTAssertEqual(r["success"] as? Bool, false); XCTAssertTrue(failure(r).contains("ymux_replace_goal_owner"), failure(r))
        r = await update(["project_ids": [meta.id], "provider": "codex", "model": "c1", "effort": "high"])
        XCTAssertEqual(r["success"] as? Bool, false, "the lead stays in meta, so there's no next lead to choose")
        XCTAssertNil(c.state.goals![0].ownerReplacementModelChoice)
        r = await update(["project_ids": []])
        XCTAssertEqual(r["success"] as? Bool, true, failure(r))

        // Routing: the project plus the model the instructions name.
        r = await update(["project_ids": [alpha.id], "provider": "codex", "model": "c1", "effort": "high", "ledger_message": "Routed to alpha (UI work)."])
        XCTAssertEqual(r["success"] as? Bool, true, failure(r))
        // Its replacement starts by itself and uses the choice up, maybe before this line.
        if c.goalOwner(c.state.goals![0])?.id == lead.id { XCTAssertEqual(c.state.goals![0].ownerReplacementModelChoice, high) }

        // The replacement starts in alpha with that model and gets no routing instructions.
        for _ in 0..<200 where c.goalOwner(c.state.goals![0]) == nil || c.goalOwner(c.state.goals![0])?.id == lead.id {
            try? await c.ensureGoalOwner(goal.id); try await Task.sleep(nanoseconds: 10_000_000)
        }
        let next = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(next.id, lead.id)
        XCTAssertEqual(next.projectID, alpha.id); XCTAssertEqual(next.modelChoice, high)
        XCTAssertNil(c.state.goals![0].ownerReplacementModelChoice, "used once")
        XCTAssertFalse(c.currentInstructions(next).contains("routing_instructions"))
    }
}
