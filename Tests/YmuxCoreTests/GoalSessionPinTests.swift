import XCTest
import CSQLite
@testable import YmuxCore

final class GoalSessionPinTests: XCTestCase {
    @MainActor private func fixture(_ directory: URL) throws -> (Coordinator, Goal, Goal, Session, Session, Session) {
        let c = try Coordinator(directory: directory)
        let manager = Session(projectID: "same", title: "Owner", workspace: directory.path, manager: true)
        var worker = Session(projectID: "same", title: "Chapter", workspace: directory.path)
        var other = Session(projectID: "same", title: "Other", workspace: directory.path)
        c.state.sessions = [manager, worker, other]
        let a = try c.updateGoal(managerID: manager.id, args: ["title": "Book"])
        let b = try c.updateGoal(managerID: manager.id, args: ["title": "Other goal"])
        worker.goalID = a.id; other.goalID = b.id
        c.state.sessions = [manager, worker, other]
        return (c, a, b, manager, worker, other)
    }
    @MainActor func testPinsArePerGoalAndDoNotChangeManualSelectionOrExecution() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, a, b, owner, worker, other) = try fixture(dir)
        c.ui.selectGoal(a.id)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let goals = try encoder.encode(c.state.goals), sessions = try encoder.encode(c.state.sessions)
        try c.pinSession(worker.id, forGoal: a.id)
        XCTAssertEqual(c.ui.selectedID, owner.id, "Context menu must not change the selected card")
        try c.pinSession(other.id, forGoal: b.id)
        c.ui.selectGoal(b.id); XCTAssertEqual(c.ui.selectedID, other.id)
        c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, worker.id)
        c.ui.selectedID = owner.id; c.ui.openGoalDiscussion(a.id)
        XCTAssertEqual(c.ui.selectedID, owner.id, "Browsing within the current goal remains possible")
        c.ui.selectGoal(b.id); c.ui.openGoalDiscussion(a.id)
        XCTAssertEqual(c.ui.selectedID, worker.id)
        try c.pinSession(nil, forGoal: a.id)
        XCTAssertEqual(c.ui.selectedID, worker.id)
        c.ui.selectGoal(b.id); c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, owner.id)
        XCTAssertEqual(c.pinnedSessionID(for: b.id), other.id)
        XCTAssertEqual(try encoder.encode(c.state.goals), goals)
        XCTAssertEqual(try encoder.encode(c.state.sessions), sessions)
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testInvalidPinsFallBackAndAreRejected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, a, b, owner, worker, other) = try fixture(dir)
        XCTAssertThrowsError(try c.pinSession(other.id, forGoal: a.id))
        XCTAssertThrowsError(try c.pinSession("missing", forGoal: a.id))
        XCTAssertThrowsError(try c.pinSession(worker.id, forGoal: "missing"))
        try c.pinSession(worker.id, forGoal: a.id)
        c.state.sessions[1].archived = true
        XCTAssertThrowsError(try c.pinSession(worker.id, forGoal: a.id))
        c.ui.selectGoal(b.id); c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, owner.id)
        XCTAssertNil(c.pinnedSessionID(for: a.id))
        c.state.sessions[1].archived = false; c.state.sessions[1].goalID = b.id
        c.ui.selectGoal(b.id); c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, owner.id)
        c.state.sessions.removeAll { $0.id == worker.id }
        c.ui.selectGoal(b.id); c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, owner.id)
        try c.pinSession(nil, forGoal: a.id); XCTAssertNil(c.state.goalPinnedSessionIDs)
    }
    @MainActor func testDescendantCanvasSessionCanBePinnedWithoutChangingGoalScope() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, a, b, _, _, other) = try fixture(dir)
        c.state.goals![1].parentGoalID = a.id
        try c.pinSession(other.id, forGoal: a.id)
        c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, other.id); XCTAssertEqual(c.ui.selectedGoalID, a.id)
        c.ui.selectedID = other.id; XCTAssertEqual(c.ui.selectedGoalID, a.id)
        c.state.goals![1].parentGoalID = nil
        XCTAssertNil(c.pinnedSessionID(for: a.id))
        c.ui.selectGoal(b.id); c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedID, a.managerID)
    }
    @MainActor func testPinsReloadAndLegacySnapshotsDecode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var goalID = "", workerID = ""
        do {
            let (c, a, _, _, worker, _) = try fixture(dir)
            goalID = a.id; workerID = worker.id
            try c.pinSession(worker.id, forGoal: a.id)
        }
        let c = try Coordinator(directory: dir)
        c.ui.selectGoal(goalID); XCTAssertEqual(c.ui.selectedID, workerID)
        XCTAssertEqual(c.state.goalPinnedSessionIDs, [goalID: workerID])
        let old = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(Snapshot()))
        XCTAssertNil(old.goalPinnedSessionIDs)
    }
    @MainActor func testFailedSaveRollsBackPinAndUnpin() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, a, _, owner, worker, _) = try fixture(dir)
        c.state.sessions[0].coordinatorGoalID = a.id
        try c.pinSession(worker.id, forGoal: a.id)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER deny_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(FAIL, 'fixture'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try c.pinSession(owner.id, forGoal: a.id))
        XCTAssertEqual(c.pinnedSessionID(for: a.id), worker.id)
        XCTAssertThrowsError(try c.pinSession(nil, forGoal: a.id))
        XCTAssertEqual(c.pinnedSessionID(for: a.id), worker.id)
    }
}
