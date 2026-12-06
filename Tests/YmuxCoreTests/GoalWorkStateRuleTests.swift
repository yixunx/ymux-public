import XCTest
@testable import YmuxCore

/// #267: agents often set work_state=human without the request the user must act on.
/// The rule, what the tool schema and policies tell the agent about it, and what
/// the rejection says to send.
final class GoalWorkStateRuleTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-work-state-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"
        var goal = Goal(managerID: owner.id, title: "Ship it")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        c.state.sessions = [owner]; c.state.goals = [goal]
        return (c, root, goal.id, owner.id)
    }
    @MainActor private func update(_ c: Coordinator, _ id: String, _ owner: String, _ args: Object) throws -> Goal {
        var a = args; a["goal_id"] = id; a["expected_revision"] = c.state.goals!.first { $0.id == id }!.revision
        return try c.updateGoal(managerID: owner, args: a, automaticOwner: true)
    }
    private func message(_ error: Error) -> String { error.localizedDescription }

    @MainActor func testHumanNeedsAnActionInTheSameCallUnlessOneIsOpen() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let before = c.state.goals![0]
        // A review request without the action, and one with only blank actions, are refused with nothing saved.
        for args: Object in [["work_state": "human", "ledger_message": "Done, please review"],
                             ["work_state": "human", "human_actions": [] as [String], "ledger_message": "Done"],
                             ["work_state": "human", "human_actions": ["  "]]] {
            XCTAssertThrowsError(try update(c, id, owner, args)) { error in
                let text = message(error)
                // It says what to send, with an example, and the alternatives.
                XCTAssertTrue(text.contains("human_actions=[\"Review [the PR]"), text)
                XCTAssertTrue(text.contains("work_state=\"human\"") && text.contains("work_state=\"agent\""), text)
            }
        }
        XCTAssertEqual(c.state.goals![0].revision, before.revision, "a refused update changes nothing")
        XCTAssertEqual(c.state.goals![0].ledgerEntries?.count, before.ledgerEntries?.count)

        // The action in the same call works, and while it is open later updates need not repeat it.
        var goal = try update(c, id, owner, ["work_state": "human", "human_actions": ["Review [the PR](https://github.com/o/r/pull/1)"], "ledger_message": "Ready"])
        XCTAssertEqual(goal.workState, "human"); XCTAssertEqual(goal.humanActions.count, 1)
        goal = try update(c, id, owner, ["ledger_message": "Still here"])
        XCTAssertEqual(goal.workState, "human"); XCTAssertEqual(goal.humanActions.count, 1)
        goal = try update(c, id, owner, ["work_state": "human", "title": "Ship it now"])
        XCTAssertEqual(goal.workState, "human"); XCTAssertEqual(goal.humanActions.count, 1, "an open action counts")
        // Clearing the list while leaving work_state out hands the goal back to the agent; keeping human with it empty is refused.
        XCTAssertThrowsError(try update(c, id, owner, ["work_state": "human", "human_actions": [] as [String]]))
        goal = try update(c, id, owner, ["human_actions": [] as [String]])
        XCTAssertEqual(goal.workState, "agent"); XCTAssertTrue(goal.humanActions.isEmpty)
    }

    @MainActor func testExternalNeedsACompleteCheckAndSaysWhatToSend() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let soon = ISO8601DateFormatter().string(from: Date().addingTimeInterval(10))
        for args: Object in [["work_state": "external"],
                             ["work_state": "external", "external_checks": [["condition": "CI passes", "check_method": "gh pr checks 1", "next_check_at": soon]]]] {
            XCTAssertThrowsError(try update(c, id, owner, args)) { error in
                let text = message(error)
                XCTAssertTrue(text.contains("external_checks=[{\"condition\"") && text.contains("at least 60 seconds ahead") && text.contains("work_state=\"agent\""), text)
            }
        }
        let later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let goal = try update(c, id, owner, ["work_state": "external", "external_checks": [["condition": "CI passes", "check_method": "gh pr checks 1", "next_check_at": later]]])
        XCTAssertEqual(goal.workState, "external"); XCTAssertEqual(goal.checks.count, 1)
    }

    @MainActor func testTheToolAndPoliciesStateTheRuleWhereAgentsRead() throws {
        let tool = try XCTUnwrap(Coordinator.goalTools.first { $0["name"] as? String == "ymux_update_goal" })
        let properties = try XCTUnwrap((tool["inputSchema"] as? Object)?["properties"] as? Object)
        let workState = try XCTUnwrap((properties["work_state"] as? Object)?["description"] as? String)
        let actions = try XCTUnwrap((properties["human_actions"] as? Object)?["description"] as? String)
        XCTAssertTrue(workState.contains("human requires human_actions (sent in this call, or already open on the goal)"), workState)
        XCTAssertTrue(actions.contains("Send it in the call that sets work_state=human"), actions)
        XCTAssertEqual((properties["human_actions"] as? Object)?["type"] as? String, "array")
        let description = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(description.contains("human needs human_actions and external needs external_checks in the same call, unless the goal already has one"), description)
        XCTAssertFalse(description.contains("human requires a concrete human action and external requires a scheduled check"))
        XCTAssertLessThanOrEqual(description.utf16.count, 3800, "Claude passes only the first 4,096 characters of a tool description (#182)")
        // Owner, completion and manager text agree with it.
        XCTAssertTrue(Coordinator.goalCompletionInstructions.contains("set work_state=human with a specific human_actions request, in the same update"))
        XCTAssertTrue(Coordinator.goalOwnerInstructions.contains("human with a concrete human_actions request in the same call if the user must act"))
        XCTAssertTrue(Coordinator.managerInstructions.contains("Human requires a concrete human_actions request in the same update unless one is already open"))
    }
}
