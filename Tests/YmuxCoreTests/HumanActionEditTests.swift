import XCTest
@testable import YmuxCore

final class HumanActionEditTests: XCTestCase {
    @MainActor func testEditingAnActionRecordsItWithoutTellingTheLead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-action-edit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "same", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Launch", "human_actions": ["Book Friday", "Email the venue"]])
        let updates = c.state.supervisorUpdates?.count ?? 0, review = c.state.goals![0].reviewState
        let now = Date().addingTimeInterval(60)
        try c.editHumanAction(goal.id, action: "Book Friday", to: "  Confirm the Friday booking by phone\n", now: now)
        let current = c.state.goals![0]
        // Same position, nothing queued for the lead, revision moved so a stale update is refused.
        XCTAssertEqual(current.humanActions, ["Confirm the Friday booking by phone", "Email the venue"])
        XCTAssertEqual(c.state.supervisorUpdates?.count ?? 0, updates); XCTAssertEqual(current.reviewState, review)
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertEqual(current.revision, goal.revision + 1)
        XCTAssertThrowsError(try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": ["Book Friday"]]))
        // The discussion shows the change, and the edited action is the newest request.
        let entry = try XCTUnwrap(c.goalLedger(goal.id).last)
        XCTAssertEqual(entry.authorID, "human"); XCTAssertEqual(entry.quotedAction, "Book Friday")
        XCTAssertEqual(entry.actions, ["Confirm the Friday booking by phone"]); XCTAssertEqual(entry.createdAt, now)
        XCTAssertEqual(c.newestRequestDate(current), now)
        // Replying and completing work on the new text.
        XCTAssertThrowsError(try c.completeHumanAction(goal.id, action: "Book Friday"))
        try c.completeHumanAction(goal.id, action: "Confirm the Friday booking by phone")
        XCTAssertEqual(c.state.goals![0].humanActions, ["Email the venue"])
    }

    @MainActor func testInvalidEditsChangeNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-action-edit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "same", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Launch", "human_actions": ["Book Friday", "Email the venue"]])
        let before = c.state.goals![0]
        XCTAssertThrowsError(try c.editHumanAction(goal.id, action: "Book Friday", to: " \n"))
        XCTAssertThrowsError(try c.editHumanAction(goal.id, action: "Book Friday", to: String(repeating: "x", count: 2001)))
        XCTAssertThrowsError(try c.editHumanAction(goal.id, action: "Book Friday", to: "Email the venue"))
        XCTAssertThrowsError(try c.editHumanAction(goal.id, action: "Gone", to: "New"))
        try c.editHumanAction(goal.id, action: "Book Friday", to: "Book Friday")
        XCTAssertEqual(c.state.goals![0].humanActions, before.humanActions); XCTAssertEqual(c.state.goals![0].revision, before.revision)
        XCTAssertEqual(c.goalLedger(goal.id).count, before.ledgerEntries?.count ?? 0)
    }
}
