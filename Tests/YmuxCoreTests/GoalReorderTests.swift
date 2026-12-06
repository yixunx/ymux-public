import XCTest
@testable import YmuxCore

final class GoalReorderTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-reorder-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        c.state.goals = ["A", "Hidden", "B", "C"].map {
            var g = Goal(managerID: "owner", title: $0)
            g.workState = GoalWorkState.human.rawValue
            g.humanActions = ["Review"]
            return g
        }
        for i in c.state.goals!.indices { c.initializeLedger(&c.state.goals![i]) }
        try c.persist("fixture")
        return (c, root)
    }
    @MainActor func testDropMovesBothDirectionsInFilteredListAndPersistsWithoutWork() throws {
        var c: Coordinator!; let root: URL
        (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goals = c.state.goals!, a = goals[0], hidden = goals[1], b = goals[2], last = goals[3]
        c.ui.selectGoal(b.id)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let beforeGoals = try encoder.encode(c.state.goals)
        let beforeReceipts = c.state.receipts.count
        XCTAssertTrue(try c.placeGoal(a.id, relativeTo: last.id, after: true, among: [a.id, b.id, last.id]))
        XCTAssertEqual(c.orderedGoals.map(\.id), [hidden.id, b.id, last.id, a.id])
        XCTAssertTrue(try c.placeGoal(last.id, relativeTo: b.id, after: false, among: [b.id, last.id, a.id]))
        XCTAssertEqual(c.orderedGoals.map(\.id), [hidden.id, last.id, b.id, a.id])
        XCTAssertEqual(c.ui.selectedGoalID, b.id)
        XCTAssertEqual(try encoder.encode(c.state.goals), beforeGoals)
        XCTAssertEqual(c.state.receipts.count, beforeReceipts)
        XCTAssertTrue(c.state.sessions.isEmpty)
        c = nil
        let restored = try Coordinator(directory: root)
        XCTAssertEqual(restored.orderedGoals.map(\.id), [hidden.id, last.id, b.id, a.id])
    }
    /// The insertion line sits between two rows; either neighbouring edge names the same slot.
    @MainActor func testEitherEdgeOfAGapPlacesTheGoalThere() throws {
        let (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goals = c.state.goals!, a = goals[0], b = goals[2], last = goals[3]
        let visible = [a.id, b.id, last.id]
        XCTAssertTrue(try c.placeGoal(a.id, relativeTo: b.id, after: true, among: visible))
        XCTAssertEqual(c.orderedGoals.filter { visible.contains($0.id) }.map(\.id), [b.id, a.id, last.id])
        XCTAssertTrue(try c.placeGoal(last.id, relativeTo: a.id, after: false, among: visible))
        XCTAssertEqual(c.orderedGoals.filter { visible.contains($0.id) }.map(\.id), [b.id, last.id, a.id])
        XCTAssertTrue(try c.placeGoal(b.id, relativeTo: a.id, after: true, among: visible))
        XCTAssertEqual(c.orderedGoals.filter { visible.contains($0.id) }.map(\.id), [last.id, a.id, b.id])
    }
    @MainActor func testNoOpPlacementsAreNotOffered() throws {
        let (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goals = c.state.goals!, a = goals[0], b = goals[2], last = goals[3]
        let visible = [a.id, b.id, last.id]
        XCTAssertFalse(c.canPlaceGoal(a.id, relativeTo: b.id, after: false, among: visible), "Already directly above b")
        XCTAssertFalse(c.canPlaceGoal(b.id, relativeTo: a.id, after: true, among: visible), "Already directly below a")
        XCTAssertTrue(c.canPlaceGoal(b.id, relativeTo: a.id, after: false, among: visible))
        XCTAssertFalse(try c.placeGoal(a.id, relativeTo: b.id, after: false, among: visible))
        XCTAssertNil(c.state.goalOrder)
    }
    @MainActor func testDropsRejectHiddenMissingSelfAndDoneTargets() throws {
        let (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goals = c.state.goals!, a = goals[0], hidden = goals[1], b = goals[2]
        let visible = [a.id, b.id]
        XCTAssertFalse(try c.placeGoal(hidden.id, relativeTo: a.id, after: false, among: visible))
        XCTAssertFalse(try c.placeGoal(a.id, relativeTo: hidden.id, after: true, among: visible))
        XCTAssertFalse(try c.placeGoal(a.id, relativeTo: a.id, after: true, among: visible))
        XCTAssertFalse(try c.placeGoal("missing", relativeTo: a.id, after: false, among: ["missing", a.id]))
        XCTAssertFalse(try c.placeGoal(a.id, relativeTo: "missing", after: true, among: [a.id, "missing"]))
        c.state.goals![2].status = "done"
        XCTAssertFalse(try c.placeGoal(a.id, relativeTo: b.id, after: true, among: visible))
        XCTAssertFalse(try c.placeGoal(b.id, relativeTo: a.id, after: false, among: visible))
        XCTAssertNil(c.state.goalOrder)
    }
    @MainActor func testSiblingReorderPreservesParentageAndOtherFamilies() throws {
        let (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = c.state.goals![0], first = c.state.goals![2], second = c.state.goals![3]
        c.state.goals![2].parentGoalID = parent.id
        c.state.goals![3].parentGoalID = parent.id
        let beforeRoots = c.goalRoots.map(\.id)
        XCTAssertTrue(try c.placeGoal(second.id, relativeTo: first.id, after: false, among: [first.id, second.id]))
        XCTAssertEqual(c.goalChildren(parent.id).map(\.id), [second.id, first.id])
        XCTAssertEqual(c.goalRoots.map(\.id), beforeRoots)
        XCTAssertEqual(c.goalAncestors(second.id)?.map(\.id), [parent.id])
        XCTAssertFalse(try c.placeGoal(parent.id, relativeTo: first.id, after: false, among: [second.id, first.id]))
    }
}
