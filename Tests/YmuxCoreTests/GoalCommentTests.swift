import XCTest
import CSQLite
@testable import YmuxCore

final class GoalCommentTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-comments-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        let manager = Session(projectID: root.path, title: "Owner", workspace: root.path, manager: true)
        c.state.sessions = [manager]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Discussion", "human_actions": ["Review"]])
        _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Agent **original**", "human_actions": ["Review", "Check result"]])
        try c.postGoalLedgerReply(goal.id, text: "User original", action: "Review")
        return (c, root, goal.id, manager.id)
    }

    @MainActor func testUserAndAgentEditsKeepIdentityAndAppendArchiveCorrections() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let entries = c.goalLedger(id), user = entries.last!, agent = entries.first { $0.kind == "message" }!
        c.flushLedgerExports()
        let url = try XCTUnwrap(c.goalLedgerURL(id))
        c.flushLedgerExports()
        try (String(contentsOf: url) + "\nPersonal annotation.\n").write(to: url, atomically: true, encoding: .utf8)
        let inbox = c.state.supervisorUpdates!, review = c.state.goals![0].reviewGeneration
        try c.editGoalLedgerComment(id, entryID: user.id, text: "User **corrected**", expectedRevision: 0)
        try c.editGoalLedgerComment(id, entryID: agent.id, text: "Agent corrected", expectedRevision: 0)
        let changed = c.goalLedger(id)
        XCTAssertEqual(changed.map(\.id), entries.map(\.id))
        XCTAssertEqual(changed.last?.quotedAction, "Review")
        XCTAssertEqual(changed.last?.createdAt, user.createdAt)
        XCTAssertEqual(changed.first { $0.id == agent.id }?.authorID, owner)
        XCTAssertEqual(changed.first { $0.id == agent.id }?.actions, ["Check result"])
        XCTAssertNotNil(changed.last?.editedAt)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.detail), inbox.map(\.detail), "History edits do not resend or rewrite instructions")
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.id), inbox.map(\.id))
        XCTAssertEqual(c.state.goals![0].reviewGeneration, review)
        XCTAssertTrue(c.state.receipts.isEmpty)
        c.flushLedgerExports()
        let archive = try String(contentsOf: url)
        for text in ["User original", "User **corrected**", "Agent corrected", "Comment edited by you", "Personal annotation."] { XCTAssertTrue(archive.contains(text), text) }
        XCTAssertEqual(archive.components(separatedBy: "<!-- ymux-entry:\(user.id):revision:1 -->").count, 2)
        c.flushLedgerExports()
        c.exportGoalLedgers(); XCTAssertEqual(try String(contentsOf: url), archive)
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("ymux.sqlite")).goals![0].ledgerEntries, changed)
    }

    @MainActor func testDeleteRetainsCursorAndOpenActionsWithoutReopeningOrCancellingWork() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let entry = c.goalLedger(id).first { $0.kind == "message" }!
        try c.saveGoalLedgerDraft(id, draft: GoalLedgerDraft(text: "Unsaved next reply"))
        let status = c.state.goals![0].status, actions = c.state.goals![0].humanActions
        try c.deleteGoalLedgerComment(id, entryID: entry.id, expectedRevision: 0)
        let deleted = try XCTUnwrap(c.goalLedger(id).first { $0.id == entry.id })
        XCTAssertEqual(deleted.body, ""); XCTAssertNotNil(deleted.deletedAt); XCTAssertFalse(deleted.canModify)
        XCTAssertEqual(deleted.actions, entry.actions)
        XCTAssertEqual(c.state.goals![0].status, status); XCTAssertEqual(c.state.goals![0].humanActions, actions)
        XCTAssertEqual(c.goalLedgerDraft(id).text, "Unsaved next reply")
        let page = try c.goalLedgerPage(id, managerID: owner, afterID: entry.id)
        XCTAssertEqual((page["entries"] as? [Object])?.first?["markdown"] as? String, "User original")
        let all = try c.goalLedgerPage(id, managerID: owner, limit: 20)
        let row = try XCTUnwrap((all["entries"] as? [Object])?.first { string($0["id"]) == entry.id })
        XCTAssertTrue(row["deleted_at"] is String); XCTAssertEqual(row["modified_by"] as? String, "human")
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("ymux.sqlite")).goals![0].ledgerEntries, c.goalLedger(id))
        c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: XCTUnwrap(c.goalLedgerURL(id))).contains("Comment deleted by you"))
    }

    @MainActor func testStaleEmptyOversizedAndTimelineMutationsAreRejected() throws {
        let (c, root, id, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let entry = c.goalLedger(id).last!, description = c.goalLedger(id).first!
        for text in [" \n ", String(repeating: "x", count: 32001)] {
            XCTAssertThrowsError(try c.editGoalLedgerComment(id, entryID: entry.id, text: text, expectedRevision: 0))
        }
        XCTAssertThrowsError(try c.deleteGoalLedgerComment(id, entryID: description.id, expectedRevision: 0))
        XCTAssertThrowsError(try c.editGoalLedgerComment("other-goal", entryID: entry.id, text: "Wrong goal", expectedRevision: 0))
        try c.editGoalLedgerComment(id, entryID: entry.id, text: "New version", expectedRevision: 0)
        XCTAssertThrowsError(try c.editGoalLedgerComment(id, entryID: entry.id, text: "Stale version", expectedRevision: 0))
        XCTAssertThrowsError(try c.deleteGoalLedgerComment(id, entryID: entry.id, expectedRevision: 0))
        try c.deleteGoalLedgerComment(id, entryID: entry.id, expectedRevision: 1)
        XCTAssertThrowsError(try c.deleteGoalLedgerComment(id, entryID: entry.id, expectedRevision: 2))
        XCTAssertThrowsError(try c.editGoalLedgerComment(id, entryID: entry.id, text: "Resurrect", expectedRevision: 2))
    }

    @MainActor func testActionAndLifecycleEntriesCanBeDeletedWithoutChangingWork() throws {
        let (c, root, id, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.completeHumanAction(id, action: "Check result")
        try c.setGoalStatus(id, status: "done")
        let entries = c.goalLedger(id).filter { ["actions", "completion", "status"].contains($0.kind) }
        XCTAssertEqual(Set(entries.map(\.kind)), Set(["actions", "completion", "status"]))
        let before = c.state.goals![0], inbox = c.state.supervisorUpdates?.map(\.id)
        for entry in entries {
            XCTAssertThrowsError(try c.editGoalLedgerComment(id, entryID: entry.id, text: "Rewritten event", expectedRevision: 0))
            try c.deleteGoalLedgerComment(id, entryID: entry.id, expectedRevision: 0)
            XCTAssertNotNil(c.goalLedger(id).first { $0.id == entry.id }?.deletedAt)
        }
        XCTAssertEqual(c.state.goals![0].status, before.status)
        XCTAssertEqual(c.state.goals![0].humanActions, before.humanActions)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, before.reviewGeneration)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.id), inbox)
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("ymux.sqlite")).goals![0].ledgerEntries, c.goalLedger(id))
    }

    @MainActor func testFailedCommitRollsBackCommentAndArchive() throws {
        let (c, root, id, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let entries = c.goalLedger(id), revision = c.state.goals![0].revision
        c.flushLedgerExports()
        let url = try XCTUnwrap(c.goalLedgerURL(id)), archive = try Data(contentsOf: url)
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(root.appendingPathComponent("ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try c.editGoalLedgerComment(id, entryID: entries.last!.id, text: "Will fail", expectedRevision: 0))
        XCTAssertThrowsError(try c.deleteGoalLedgerComment(id, entryID: entries.last!.id, expectedRevision: 0))
        XCTAssertEqual(c.goalLedger(id), entries); XCTAssertEqual(c.state.goals![0].revision, revision)
        c.flushLedgerExports()
        XCTAssertEqual(try Data(contentsOf: url), archive)
    }

    @MainActor func testArchiveFailureRetriesLatestEditWithoutOverwritingExternalNotes() throws {
        let (c, root, id, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.flushLedgerExports()
        let url = try XCTUnwrap(c.goalLedgerURL(id)), saved = try String(contentsOf: url), entry = c.goalLedger(id).last!
        try "Unrelated file".write(to: url, atomically: true, encoding: .utf8)
        try c.editGoalLedgerComment(id, entryID: entry.id, text: "Durable edit", expectedRevision: 0)
        c.flushLedgerExports()
        XCTAssertNotNil(c.ledgerExportErrors[id]); XCTAssertEqual(c.goalLedger(id).last?.body, "Durable edit")
        c.flushLedgerExports()
        XCTAssertEqual(try String(contentsOf: url), "Unrelated file")
        try (saved + "\nExternal note.\n").write(to: url, atomically: true, encoding: .utf8)
        c.exportGoalLedgers()
        c.flushLedgerExports()
        XCTAssertNil(c.ledgerExportErrors[id])
        c.flushLedgerExports()
        let updated = try String(contentsOf: url)
        XCTAssertTrue(updated.contains("External note.")); XCTAssertTrue(updated.contains("Durable edit"))
        try c.editGoalLedgerComment(id, entryID: entry.id, text: "Second edit", expectedRevision: 1)
        c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: url).contains("Second edit"))
    }

    @MainActor func testCompletedGoalHistoryCanChangeWithoutRestartingIt() throws {
        let (c, root, id, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.setGoalStatus(id, status: "done")
        let entry = c.goalLedger(id).first { $0.kind == "message" }!, generation = c.state.goals![0].reviewGeneration
        try c.editGoalLedgerComment(id, entryID: entry.id, text: "Corrected after completion", expectedRevision: 0)
        try c.deleteGoalLedgerComment(id, entryID: entry.id, expectedRevision: 1)
        XCTAssertEqual(c.state.goals![0].status, "done")
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
}
