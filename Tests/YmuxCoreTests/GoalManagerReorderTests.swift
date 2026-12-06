import XCTest
import CSQLite
@testable import YmuxCore

final class GoalManagerReorderTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-manager-reorder-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        let manager = Session(projectID: root.path, title: "Goal manager", workspace: root.path, manager: true)
        c.state.sessions = [manager]
        c.state.goals = ["First", "Second", "Third"].map { title in
            var g = Goal(managerID: "separate-owner", title: title); g.humanActions = ["Review"]; g.workState = "human"; return g
        }
        for i in c.state.goals!.indices { c.initializeLedger(&c.state.goals![i]) }
        try c.persist("fixture")
        return (c, root, manager.id)
    }
    @MainActor func testManagerToolReordersSidebarWithoutChangingGoalsOrWork() throws {
        var c: Coordinator!; let root: URL; let manager: String
        (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let before = c.orderedGoals.map(\.id), desired = Array(before.reversed())
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let goals = try encoder.encode(c.state.goals), sessions = try encoder.encode(c.state.sessions)
        c.ui.selectGoal(before[1])
        let result = try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": desired, "expected_order": before]) as! Object
        XCTAssertEqual(result["changed"] as? Bool, true)
        XCTAssertEqual(c.prioritizedGoals.map(\.id), desired)
        XCTAssertEqual(try encoder.encode(c.state.goals), goals)
        XCTAssertEqual(try encoder.encode(c.state.sessions), sessions)
        XCTAssertEqual(c.ui.selectedGoalID, before[1]); XCTAssertTrue(c.state.receipts.isEmpty)
        let repeatResult = try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": desired, "expected_order": before]) as! Object
        XCTAssertEqual(repeatResult["changed"] as? Bool, false)
        c = nil
        let restored = try Coordinator(directory: root)
        XCTAssertEqual(restored.orderedGoals.map(\.id), desired)
    }
    @MainActor func testRejectsStaleOrderMembershipInvalidIDsAndOtherManagers() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let ids = c.orderedGoals.map(\.id), desired = Array(ids.reversed())
        for args: Object in [["goal_ids": [ids[0],ids[1]], "expected_order": [ids[0],ids[1]]], ["goal_ids": desired], ["goal_ids": [ids[0], ids[0]], "expected_order": ids], ["goal_ids": [ids[0], "missing"], "expected_order": [ids[0], "missing"]], ["goal_ids": [ids[0]], "expected_order": [ids[0]]], ["goal_ids": desired, "expected_order": [ids[0],ids[2],ids[1]]]] {
            XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: args))
        }
        var subordinate = Session(projectID: root.path, title: "Submanager", workspace: root.path, manager: true)
        subordinate.parentID = manager
        c.state.sessions.append(subordinate)
        for caller in [subordinate.id, "unknown"] {
            XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: caller, args: ["goal_ids": desired, "expected_order": ids]))
        }
        try c.moveGoal(ids[0], direction: 1, among: ids)
        let moved = c.state.goalOrder
        XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": desired, "expected_order": ids]))
        XCTAssertEqual(c.state.goalOrder, moved)
        c.state.goals![1].status = "snoozed"
        XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": desired, "expected_order": ids]))
        c.state.goals![1].status = "done"
        XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": desired, "expected_order": ids]))
    }

    @MainActor func testSiblingGroupSlotsAndOtherPrioritiesArePreserved() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = c.state.goals![0].id, first = c.state.goals![1].id, second = c.state.goals![2].id
        c.state.goals![1].parentGoalID = parent; c.state.goals![2].parentGoalID = parent
        var other = Goal(managerID: "other", title: "Other root"); other.humanActions = ["Review"]
        var waiting = Goal(managerID: "other", title: "Waiting"); waiting.automaticOwner = true; waiting.workState = "external"
        c.state.goals!.append(contentsOf: [other,waiting])
        let roots = c.goalRoots.map(\.id)
        _ = try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": [second,first], "expected_order": [first,second]])
        XCTAssertEqual(c.goalChildren(parent).map(\.id), [second,first]); XCTAssertEqual(c.goalRoots.map(\.id), roots)
        XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": [first,parent], "expected_order": [parent,first]]))
        XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": [waiting.id,other.id], "expected_order": [other.id,waiting.id]]))
        let summary = c.goalInfo(c.state.goals![2])
        XCTAssertEqual(summary["sidebar_order"] as? Int, 1); XCTAssertEqual(summary["sidebar_group"] as? String, "Your action")
    }

    @MainActor func testFailedSaveRollsBackOrdering() throws {
        let (c, root, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let ids = c.orderedGoals.map(\.id)
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(root.appendingPathComponent("ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try c.goalTool("ymux_reorder_goals", managerID: manager, args: ["goal_ids": Array(ids.reversed()), "expected_order": ids]))
        XCTAssertNil(c.state.goalOrder); XCTAssertEqual(c.orderedGoals.map(\.id), ids)
        XCTAssertNil(try StoreReadback.snapshot(root.appendingPathComponent("ymux.sqlite")).goalOrder)
    }
}
