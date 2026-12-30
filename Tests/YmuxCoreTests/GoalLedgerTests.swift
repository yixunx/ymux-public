import XCTest
import CSQLite
#if os(macOS)
import AppKit
import YmuxMac
#endif
#if canImport(Combine)
import Combine
#endif
@testable import YmuxCore

final class GoalLedgerTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String, Goal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-" + UUID().uuidString)
        let project = root.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let manager = Session(projectID: project.path, title: "Manager", workspace: project.path, manager: true, readOnly: true)
        c.state.sessions = [manager]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Launch", "detail": "# Launch plan\n\nReview **evidence**.", "human_actions": ["Approve", "Choose date"]])
        return (c, root, manager.id, goal)
    }
    #if os(macOS)
    /// A text paste into a reply box doesn't check the goals' archives, which took up to
    /// half a second with a few hundred goals (#432); a file paste puts back only its own
    /// goal's missing archive.
    @MainActor func testTextPasteLeavesArchivesAloneAndAFilePasteRestoresOnlyItsGoals() throws {
        let (c, root, manager, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let other = try c.updateGoal(managerID: manager, args: ["title": "Other", "detail": "Elsewhere"])
        c.exportGoalLedgers(); c.flushLedgerExports()
        func archive(_ id: String) throws -> URL {
            let goal = try XCTUnwrap(c.state.goals?.first { $0.id == id })
            return URL(fileURLWithPath: try XCTUnwrap(goal.ledgerDirectory)).appendingPathComponent(id + ".md")
        }
        let own = try archive(goal.id), elsewhere = try archive(other.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
        try FileManager.default.removeItem(at: own); try FileManager.default.removeItem(at: elsewhere)

        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.clearContents(); board.setString("words", forType: .string)
        XCTAssertNil(try c.importGoalLedgerPasteboard(goal.id, pasteboard: board), "text pastes as text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: own.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path))

        let source = root.appendingPathComponent("plan.md"); try Data("# Plan".utf8).write(to: source)
        board.clearContents(); board.writeObjects([source as NSURL])
        XCTAssertNotNil(try c.importGoalLedgerPasteboard(goal.id, pasteboard: board))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path), "another goal's archive waits for its own turn")
    }
    #endif
    @MainActor func testRepliesCompletionsAndAgentPostsSurviveAcknowledgementAndRestart() throws {
        let (c, root, manager, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let baseline = c.goalLedger(goal.id)
        XCTAssertEqual(baseline.map(\.kind), ["description", "actions"])
        try c.replyToHumanAction(goal.id, action: "Approve", text: "Need **more detail**.\n\n[Evidence](https://example.com)")
        try c.completeHumanAction(goal.id, action: "Choose date")
        try c.sendGoalMessage(goal.id, text: "A general follow-up")
        XCTAssertEqual(c.goalLedger(goal.id).map(\.authorID), ["goal", manager, "human", "human", "human"])
        XCTAssertEqual(c.goalLedger(goal.id)[2].quotedAction, "Approve")
        XCTAssertEqual(c.goalLedger(goal.id)[3].kind, "completion")
        try c.acknowledgeInbox(manager, ids: c.state.supervisorUpdates!.map(\.id))
        XCTAssertTrue(c.state.supervisorUpdates!.isEmpty)
        let revision = c.state.goals![0].revision
        _ = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": revision, "ledger_message": "Here is the clarification.", "human_actions": ["Review clarification"], "ledgerEntries": []])
        XCTAssertEqual(c.goalLedger(goal.id).count, 6)
        XCTAssertEqual(c.goalLedger(goal.id).last?.actions, ["Review clarification"])
        XCTAssertEqual(c.goalLedger(goal.id).last?.authorID, manager)
        let disk = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(disk.goals?.first?.ledgerEntries, c.goalLedger(goal.id))
        c.flushLedgerExports()
        let archive = try String(contentsOf: XCTUnwrap(c.goalLedgerURL(goal.id)))
        for entry in c.goalLedger(goal.id) { XCTAssertEqual(archive.components(separatedBy: "<!-- ymux-entry:\(entry.id) -->").count, 2) }
        XCTAssertTrue(archive.contains("A general follow-up")); XCTAssertTrue(archive.contains("Review clarification"))
    }
    @MainActor func testColdReloadDraftsArchiveAndQueuedReply() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-restart-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var c: Coordinator? = try Coordinator(directory: root)
        let manager = Session(projectID: "missing", title: "Manager", workspace: root.path, manager: true)
        c!.state.sessions = [manager]
        let goal = try c!.updateGoal(managerID: manager.id, args: ["title": "Restart", "human_actions": ["Check"]])
        try c!.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Draft **reply**", action: "Check"))
        c = nil
        let restored = try Coordinator(directory: root)
        XCTAssertEqual(restored.goalLedgerDraft(goal.id).text, "Draft **reply**")
        XCTAssertFalse(restored.client.connected)
        try restored.postGoalLedgerReply(goal.id, text: "Confirmed after restart", action: "Check")
        XCTAssertEqual(restored.goalLedger(goal.id).last?.body, "Confirmed after restart")
        XCTAssertTrue(restored.state.goals![0].humanActions.isEmpty)
        XCTAssertEqual(restored.state.supervisorUpdates?.count, 1)
        XCTAssertEqual(restored.state.goals![0].reviewState, "pending")
        XCTAssertTrue(restored.state.receipts.isEmpty)
    }
    @MainActor func testDraftSaveDoesNotPublishWorkspaceOrChangeDiscussion() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let entries = c.goalLedger(goal.id), revision = c.state.goals![0].revision
        c.flushLedgerExports()
        let archive = try Data(contentsOf: XCTUnwrap(c.goalLedgerURL(goal.id)))
        var publications = 0
        let subscription = c.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Typing stays local", action: "Approve"))
        XCTAssertEqual(publications, 0, "Draft edits must not invalidate the entire workspace")
        XCTAssertEqual(c.goalLedger(goal.id), entries)
        XCTAssertEqual(c.state.goals![0].revision, revision)
        c.flushLedgerExports()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(c.goalLedgerURL(goal.id))), archive)
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).goalLedgerDrafts?[goal.id]?.text, "Typing stays local")
    }
    @MainActor func testTypingBurstCoalescesWritesWithoutWorkspacePublication() async throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("data/ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE draft_writes(n); CREATE TABLE state_writes(n); CREATE TRIGGER count_draft_insert AFTER INSERT ON drafts BEGIN INSERT INTO draft_writes VALUES(1); END; CREATE TRIGGER count_draft_update AFTER UPDATE ON drafts BEGIN INSERT INTO draft_writes VALUES(1); END; CREATE TRIGGER count_state_write AFTER UPDATE ON meta BEGIN INSERT INTO state_writes VALUES(1); END", nil, nil, nil), SQLITE_OK)
        func writes(_ table: String = "draft_writes") -> Int {
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            sqlite3_prepare_v2(db, "SELECT count(*) FROM \(table)", -1, &statement, nil); sqlite3_step(statement)
            return Int(sqlite3_column_int(statement, 0))
        }
        var publications = 0
        let subscription = c.objectWillChange.sink { publications += 1 }; defer { subscription.cancel() }
        for n in 1...104 { c.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: String(repeating: "x", count: n), action: "Approve")) }
        XCTAssertEqual(writes(), 0)
        XCTAssertEqual(c.goalLedgerDraft(goal.id).text.count, 104)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(writes(), 1)
        XCTAssertEqual(writes("state_writes"), 0, "Typing must not rewrite the whole workspace state")
        XCTAssertEqual(publications, 0)
        let stored = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(stored.goalLedgerDrafts?[goal.id], c.goalLedgerDraft(goal.id))
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testNavigationAndQuitFlushLatestDraftsWithoutClobberingGoalChanges() throws {
        let (c, root, manager, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let other = try c.updateGoal(managerID: manager, args: ["title": "Other"])
        c.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Draft one", action: "Approve"))
        c.stageGoalLedgerDraft(other.id, draft: GoalLedgerDraft(text: "Draft two"))
        try c.flushGoalLedgerDrafts()
        c.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Latest keystroke", action: "Approve"))
        try c.renameGoal(goal.id, title: "Renamed while typing", expectedRevision: c.state.goals![0].revision)
        c.stageGoalLedgerDraft(other.id, draft: GoalLedgerDraft(text: "![Image](assets/test/image.png)"))
        try c.recordQuit()
        let stored = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(stored.goals?.first?.title, "Renamed while typing")
        XCTAssertEqual(stored.goalLedgerDrafts?[goal.id]?.text, "Latest keystroke")
        XCTAssertEqual(stored.goalLedgerDrafts?[other.id]?.text, "![Image](assets/test/image.png)")
        XCTAssertNil(c.ledgerDraftSaveTask)
    }
    @MainActor func testContinuousTypingDoesNotPostponeAutosaveIndefinitely() async throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        for n in 1...8 {
            c.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Continuous \(n)"))
            try await Task.sleep(for: .milliseconds(100))
        }
        let checkpoint = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertFalse(checkpoint.goalLedgerDrafts?[goal.id]?.text.isEmpty ?? true)
        try c.flushGoalLedgerDrafts()
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).goalLedgerDrafts?[goal.id]?.text, "Continuous 8")
    }
    @MainActor func testDraftOnlySavesSurviveRestartAndFoldIntoNextFullSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-drafts-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var c: Coordinator? = try Coordinator(directory: root)
        let manager = Session(projectID: "missing", title: "Manager", workspace: root.path, manager: true)
        c!.state.sessions = [manager]
        let goal = try c!.updateGoal(managerID: manager.id, args: ["title": "Restart"])
        var newGoal = NewGoalDraft(); newGoal.title = "Half-written goal"
        c!.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Typed before quitting"))
        c!.stageNewGoalDraft(newGoal)
        try c!.flushGoalLedgerDrafts()
        c = nil
        var restored: Coordinator? = try Coordinator(directory: root)
        XCTAssertEqual(restored!.goalLedgerDraft(goal.id).text, "Typed before quitting")
        XCTAssertEqual(restored!.newGoalDraft(), newGoal)
        restored!.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Newer draft"))
        try restored!.flushGoalLedgerDrafts()
        try restored!.renameGoal(goal.id, title: "Renamed", expectedRevision: restored!.state.goals![0].revision)
        restored = nil
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(root.appendingPathComponent("ymux.sqlite").path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT count(*) FROM drafts", -1, &statement, nil); sqlite3_step(statement)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 0, "A full save folds the drafts back into the state row")
        sqlite3_finalize(statement); sqlite3_close(db)
        let final = try Coordinator(directory: root)
        XCTAssertEqual(final.goalLedgerDraft(goal.id).text, "Newer draft")
        XCTAssertEqual(final.state.goals?.first?.title, "Renamed")
        XCTAssertEqual(final.newGoalDraft(), newGoal)
    }
    @MainActor func testSendingClearsBufferedDraftAtomicallyAndFailedSendRetainsIt() async throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let draft = GoalLedgerDraft(text: "Clarify before proceeding", action: "Approve")
        c.stageGoalLedgerDraft(goal.id, draft: draft)
        XCTAssertThrowsError(try c.postGoalLedgerReply(goal.id, text: draft.text, action: "Removed action"))
        XCTAssertEqual(c.goalLedgerDraft(goal.id), draft)
        try c.postGoalLedgerReply(goal.id, text: draft.text, action: draft.action)
        XCTAssertEqual(c.goalLedgerDraft(goal.id), GoalLedgerDraft())
        try await Task.sleep(for: .milliseconds(700))
        let stored = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(stored.goalLedgerDrafts?[goal.id], GoalLedgerDraft())
        XCTAssertEqual(stored.supervisorUpdates?.count, 1)
        XCTAssertEqual(stored.goals?.first?.ledgerEntries?.last?.body, draft.text)
    }
    @MainActor func testSendingStandaloneTextLeavesTheEditorsDraftInStorage() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let draft = GoalLedgerDraft(text: "Typed draft", action: "Approve")
        c.stageGoalLedgerDraft(goal.id, draft: draft)
        try c.postGoalLedgerReply(goal.id, text: "Dictated message", action: nil, clearDraft: false)
        XCTAssertEqual(c.goalLedgerDraft(goal.id), draft)
        let stored = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(stored.goalLedgerDrafts?[goal.id], draft)
        XCTAssertEqual(stored.goals?.first?.ledgerEntries?.last?.body, "Dictated message")
        XCTAssertNil(stored.goals?.first?.ledgerEntries?.last?.quotedAction)
    }
    @MainActor func testFailedAutosaveSurfacesErrorAndKeepsLatestDraftForRetry() async throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("data/ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_save BEFORE INSERT ON drafts BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        c.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Retain unsaved text"))
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(c.errorMessage?.contains("Could not save the goal draft") == true)
        XCTAssertEqual(c.goalLedgerDraft(goal.id).text, "Retain unsaved text")
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_save", nil, nil, nil), SQLITE_OK)
        try c.flushGoalLedgerDrafts()
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).goalLedgerDrafts?[goal.id]?.text, "Retain unsaved text")
    }
    @MainActor func testArchiveFailureDoesNotUndoReplyAndRetryPreservesExternalNotes() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.flushLedgerExports()
        let url = try XCTUnwrap(c.goalLedgerURL(goal.id))
        c.flushLedgerExports()
        let saved = try String(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        try "Unrelated user file".write(to: url, atomically: true, encoding: .utf8)
        try c.postGoalLedgerReply(goal.id, text: "Durable despite archive failure")
        XCTAssertEqual(c.state.supervisorUpdates?.count, 1)
        c.flushLedgerExports()
        XCTAssertNotNil(c.ledgerExportErrors[goal.id])
        c.flushLedgerExports()
        XCTAssertEqual(try String(contentsOf: url), "Unrelated user file")
        try (saved + "\nPersonal annotation that ymux must preserve.\n").write(to: url, atomically: true, encoding: .utf8)
        c.exportGoalLedgers()
        c.flushLedgerExports()
        XCTAssertNil(c.ledgerExportErrors[goal.id])
        c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: url).contains("Personal annotation"))
        c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: url).contains("Durable despite archive failure"))
        c.flushLedgerExports()
        let first = try Data(contentsOf: url); c.exportGoalLedgers(); XCTAssertEqual(try Data(contentsOf: url), first)
    }
    @MainActor func testLargeDiscussionExportsEachEntryOnceInLinearTime() throws {
        let (c, root, manager, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let entries = (0..<5000).map { GoalLedgerEntry(author: "Agent", authorID: manager, kind: "message", body: "Post \($0) mentions <!-- ymux-entry:not-closed") }
        c.state.goals?[0].ledgerEntries! += entries
        let started = Date()
        c.exportGoalLedgers()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "export must not rescan the document per entry")
        c.flushLedgerExports()
        XCTAssertNil(c.ledgerExportErrors[goal.id])
        c.flushLedgerExports()
        let url = try XCTUnwrap(c.goalLedgerURL(goal.id))
        c.flushLedgerExports()
        var archive = try String(contentsOf: url)
        let scan = Date()
        let markers = Coordinator.entryMarkers(in: archive)
        XCTAssertLessThan(Date().timeIntervalSince(scan), 5, "finding markers must be linear in the document")
        for entry in c.goalLedger(goal.id) { XCTAssertTrue(markers.contains("<!-- ymux-entry:\(entry.id) -->")) }
        XCTAssertEqual(archive.components(separatedBy: "<!-- ymux-entry:\(entries[4999].id) -->").count, 2)
        // A later post appends only itself; nothing already exported is repeated.
        try c.sendGoalMessage(goal.id, text: "One more")
        c.flushLedgerExports()
        let after = try String(contentsOf: url)
        XCTAssertTrue(after.hasPrefix(archive))
        archive = String(after.dropFirst(archive.count))
        XCTAssertEqual(archive.components(separatedBy: "<!-- ymux-entry:").count, 2)
        XCTAssertTrue(archive.contains("One more"))
    }
    @MainActor func testFailedDatabaseCommitRollsBackHistoryActionAndInboxTogether() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("data/ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        c.flushLedgerExports()
        let entries = c.goalLedger(goal.id), archive = try Data(contentsOf: XCTUnwrap(c.goalLedgerURL(goal.id)))
        XCTAssertThrowsError(try c.replyToHumanAction(goal.id, action: "Approve", text: "Cannot save"))
        XCTAssertEqual(c.goalLedger(goal.id), entries)
        XCTAssertEqual(c.state.goals![0].humanActions, ["Approve", "Choose date"])
        XCTAssertTrue((c.state.supervisorUpdates ?? []).isEmpty)
        c.flushLedgerExports()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(c.goalLedgerURL(goal.id))), archive)
    }
    @MainActor func testScopedPaginationAndRejectedPostsNeverForgeHistory() throws {
        let (c, root, manager, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let foreign = Session(projectID: "foreign", title: "Other", workspace: root.path, manager: true)
        c.state.sessions.append(foreign)
        // All open root conversations see the same goals. A subordinate manager
        // outside this goal still cannot read its ledger.
        XCTAssertNoThrow(try c.goalLedgerPage(goal.id, managerID: foreign.id))
        var subordinate = Session(projectID: "foreign", title: "Subordinate", workspace: root.path, manager: true)
        subordinate.parentID = foreign.id
        c.state.sessions.append(subordinate)
        XCTAssertThrowsError(try c.goalLedgerPage(goal.id, managerID: subordinate.id))
        for n in 0..<12 { try c.sendGoalMessage(goal.id, text: "Message \(n)") }
        // No cursor: the newest page, oldest first within it (#237).
        func bodies(_ page: Object) -> [String] { (page["entries"] as? [Object] ?? []).map { string($0["markdown"]) } }
        let newest = try c.goalLedgerPage(goal.id, managerID: manager, limit: 3)
        XCTAssertEqual(bodies(newest), ["Message 9", "Message 10", "Message 11"])
        XCTAssertTrue(newest["next_id"] is NSNull)
        XCTAssertNil(newest["note"])
        XCTAssertEqual(newest["ledger_path"] as? String, c.goalLedgerURL(goal.id)?.path)
        let entry = try XCTUnwrap((newest["entries"] as? [Object])?.first)
        XCTAssertEqual(Set(entry.keys), ["id", "author", "author_id", "kind", "markdown", "created_at"])
        // before_id pages back to the start, without gaps or repeats.
        let older = try c.goalLedgerPage(goal.id, managerID: manager, beforeID: string(newest["before_id"]), limit: 3)
        XCTAssertEqual(bodies(older), ["Message 6", "Message 7", "Message 8"])
        XCTAssertEqual(string(older["next_id"]), c.goalLedger(goal.id).first { $0.body == "Message 8" }?.id)
        var back = older, all = bodies(older) + bodies(newest), pages = 0
        while let cursor = back["before_id"] as? String, pages < 10 {
            back = try c.goalLedgerPage(goal.id, managerID: manager, beforeID: cursor, limit: 3); all = bodies(back) + all; pages += 1
        }
        XCTAssertEqual(all, c.goalLedger(goal.id).map(\.body))
        // after_id still pages forward from any entry.
        let first = c.goalLedger(goal.id)[0].id
        let forward = try c.goalLedgerPage(goal.id, managerID: manager, afterID: first, limit: 20)
        XCTAssertEqual((forward["entries"] as? [Object])?.count, c.goalLedger(goal.id).count - 1)
        XCTAssertTrue(forward["next_id"] is NSNull)
        let middle = try c.goalLedgerPage(goal.id, managerID: manager, afterID: first, limit: 5)
        XCTAssertEqual(string(middle["next_id"]), c.goalLedger(goal.id)[5].id)
        XCTAssertEqual(string(middle["before_id"]), c.goalLedger(goal.id)[1].id)
        // An oversized limit still returns a page and says why it's short.
        let capped = try c.goalLedgerPage(goal.id, managerID: manager, limit: 500)
        XCTAssertEqual((capped["entries"] as? [Object])?.count, c.goalLedger(goal.id).count)
        XCTAssertTrue(string(capped["note"]).contains("at most 20"), string(capped["note"]))
        XCTAssertThrowsError(try c.goalLedgerPage(goal.id, managerID: manager, afterID: "invalid"))
        XCTAssertThrowsError(try c.goalLedgerPage(goal.id, managerID: manager, beforeID: "invalid"))
        XCTAssertThrowsError(try c.goalLedgerPage(goal.id, managerID: manager, afterID: first, beforeID: first))
        let before = c.goalLedger(goal.id)
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": -1, "ledger_message": "Stale post"]))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "ledger_message": String(repeating: "x", count: 32001)]))
        XCTAssertEqual(c.goalLedger(goal.id), before)
    }
    @MainActor func testSnoozedDiscussionDeliveryRemainsHeld() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.setGoalStatus(goal.id, status: "snoozed", until: Date().addingTimeInterval(600))
        try c.postGoalLedgerReply(goal.id, text: "Wait for resume")
        XCTAssertEqual(c.goalLedger(goal.id).last?.body, "Wait for resume")
        XCTAssertEqual((c.inboxResult(goal.managerID)["messages"] as? [Object])?.count, 0)
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    func testMarkdownNestsIndentedListItems() {
        // The reply from #115, with a four-space sublist.
        XCTAssertEqual(LedgerMarkdown.render("- something something \n    - sub item"),
                       "<ul><li>something something<ul><li>sub item</li></ul></li></ul>")
        XCTAssertEqual(LedgerMarkdown.render("1. First\n  - a\n    - deep\n  - b\n2. Second\n\tlast"),
                       "<ol><li>First<ul><li>a<ul><li>deep</li></ul></li><li>b</li></ul></li><li>Second</li></ol><p>\tlast</p>")
        XCTAssertEqual(LedgerMarkdown.render("- one\n- two\n1. three"), "<ul><li>one</li><li>two</li></ul><ol><li>three</li></ol>")
        XCTAssertEqual(LedgerMarkdown.render("  - indented first\n- shallower"), "<ul><li>indented first</li><li>shallower</li></ul>")
    }
    func testMarkdownKeepsNumberingAcrossBlankLinesBetweenItems() {
        // The list from #133: GitHub shows 1. 2. 3., ymux showed three lists each starting at 1.
        XCTAssertEqual(LedgerMarkdown.render("1. abc\n\n2. sdflkjdsakf\n\n3. sdfds\n\n\n---"),
                       "<ol><li>abc</li><li>sdflkjdsakf</li><li>sdfds</li></ol><hr>")
        XCTAssertEqual(LedgerMarkdown.render("- a\n\n  - b\n\n- c"), "<ul><li>a<ul><li>b</li></ul></li><li>c</li></ul>")
        // A paragraph still ends the list; a list that resumes keeps its authored number.
        XCTAssertEqual(LedgerMarkdown.render("1. one\n\nbetween\n\n2. two"), "<ol><li>one</li></ol><p>between</p><ol start=\"2\"><li>two</li></ol>")
    }
    func testMarkdownTableKeepsEmptyCellsInTheirColumns() throws {
        try skipOnLinux(.markdown)
        // #211: an empty corner header cell was dropped, shifting every header one column left.
        XCTAssertEqual(LedgerMarkdown.render("| | Before | Now |\n|---|---|---|\n| Free | 0.9 GB | **14 GB** |"),
                       "<div class=\"table\"><table><thead><tr><th></th><th>Before</th><th>Now</th></tr></thead><tbody><tr><td>Free</td><td>0.9 GB</td><td><strong>14 GB</strong></td></tr></tbody></table></div>")
        // Empty cells at either end, rows without outer pipes, and short or long rows (padded or cut to the header, as on GitHub).
        XCTAssertEqual(LedgerMarkdown.render("A | B |\n--- | ---\n| | x |\n1 |\n1 | 2 | 3\n| a |  |"),
                       "<div class=\"table\"><table><thead><tr><th>A</th><th>B</th></tr></thead><tbody><tr><td></td><td>x</td></tr><tr><td>1</td><td></td></tr><tr><td>1</td><td>2</td></tr><tr><td>a</td><td></td></tr></tbody></table></div>")
        // An escaped pipe stays inside its cell.
        XCTAssertEqual(LedgerMarkdown.render("| Expr | Meaning |\n|---|---|\n| a \\| b | or |"),
                       "<div class=\"table\"><table><thead><tr><th>Expr</th><th>Meaning</th></tr></thead><tbody><tr><td>a | b</td><td>or</td></tr></tbody></table></div>")
    }
    func testMarkdownRendersRichContentAndRejectsExecutableDestinations() throws {
        try skipOnLinux(.markdown)
        let html = LedgerMarkdown.render("# Heading\n\n**bold** and `code` and [link](https://example.com)\n\n- one\n- [x] two\n\n> quoted\n\n```swift\nprint(\"<tag>\")\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n![Image](assets/goal/image.png)")
        for tag in ["<h1>", "<strong>", "<code>", "<a href=", "<ul>", "<blockquote>", "<pre>", "<table>", "<img"] { XCTAssertTrue(html.contains(tag), tag) }
        let unsafe = LedgerMarkdown.render("<script>alert(1)</script>\n[run](javascript:alert) ![bad](file:///etc/passwd)")
        XCTAssertFalse(unsafe.contains("<script>")); XCTAssertFalse(unsafe.contains("href=\"javascript:")); XCTAssertFalse(unsafe.contains("src=\"file:"))
        XCTAssertNil(LedgerMarkdown.imageURL("assets/../../secret.png"))
        XCTAssertNil(LedgerMarkdown.imageURL("assets/%2e%2e/secret.png"))
        XCTAssertFalse(LedgerMarkdown.inline("`![code](https://example.com/image.png)`").contains("<img"))
    }
    #if os(macOS)  // pasteboard, file types and image decoding: YmuxMac
    @MainActor func testClipboardImagesAndCopiedFilesRemainPortableAfterReplyAndRestart() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.setString("plain Markdown", forType: .string)
        XCTAssertNil(try c.importGoalLedgerPasteboard(goal.id, pasteboard: board))
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        memset(bitmap.bitmapData!, 255, 16)
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            board.clearContents()
            board.setData(type == .png ? bitmap.representation(using: .png, properties: [:])! : bitmap.tiffRepresentation!, forType: type)
            let markdown = try XCTUnwrap(c.importGoalLedgerPasteboard(goal.id, pasteboard: board))
            XCTAssertTrue(markdown.hasPrefix("![Image](assets/"))
            XCTAssertTrue(LedgerMarkdown.render(markdown).contains("<img"))
        }
        let file = root.appendingPathComponent("report [中文].txt")
        try Data("durable contents".utf8).write(to: file)
        board.clearContents(); board.writeObjects([file as NSURL])
        let markdown = try XCTUnwrap(c.importGoalLedgerPasteboard(goal.id, pasteboard: board))
        let target = String(markdown.split(separator: "(").last!.dropLast())
        c.flushLedgerExports()
        let base = try XCTUnwrap(c.goalLedgerURL(goal.id)).deletingLastPathComponent()
        let url = try XCTUnwrap(LedgerMarkdown.attachmentURL(target))
        let copy = try XCTUnwrap(LedgerMarkdown.attachmentFile(url, directory: base))
        XCTAssertEqual(try String(contentsOf: copy), "durable contents")
        XCTAssertTrue(LedgerMarkdown.render(markdown).contains("ymux-asset://file/"))
        try FileManager.default.removeItem(at: file)
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: markdown))
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).goalLedgerDrafts?[goal.id]?.text, markdown)
        try c.postGoalLedgerReply(goal.id, text: markdown)
        c.flushLedgerExports()
        XCTAssertTrue(try String(contentsOf: XCTUnwrap(c.goalLedgerURL(goal.id))).contains(markdown))
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).goals?.first?.ledgerEntries?.last?.body, markdown)
        XCTAssertEqual(try String(contentsOf: copy), "durable contents")
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.createSymbolicLink(at: copy, withDestinationURL: root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertNil(LedgerMarkdown.attachmentFile(url, directory: base))
        XCTAssertNil(LedgerMarkdown.attachmentURL("assets/../../private.txt"))
        XCTAssertNil(LedgerMarkdown.attachmentURL("assets/%2e%2e/private.txt"))
    }
    #endif
    #if os(macOS)  // pasteboard, file types and image decoding: YmuxMac
    @MainActor func testOversizedAttachmentReturnsAbsolutePathWithoutStoringFile() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("large report.txt")
        try Data(repeating: 0, count: 16 * 1024 * 1024 + 1).write(to: file)
        let directory = try c.goalLedgerAttachmentDirectory(goal.id)
        let markdown = try c.importGoalLedgerFile(goal.id, url: file)
        XCTAssertEqual(markdown, "`\(file.path)`")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("assets").path))
    }

    @MainActor func testAttachmentAtSizeLimitIsStored() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("report.txt")
        let data = Data(repeating: 0x61, count: 16 * 1024 * 1024)
        try data.write(to: file)
        let directory = try c.goalLedgerAttachmentDirectory(goal.id)
        let markdown = try c.importGoalLedgerFile(goal.id, url: file)
        let attachment = try XCTUnwrap(LedgerMarkdown.attachmentPaths(in: markdown, directory: directory).first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: attachment.path)), data)
    }

    @MainActor func testMixedFilePasteReturnsPathsAndAttachmentsInOrder() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let large = root.appendingPathComponent("large report.txt"), small = root.appendingPathComponent("small.txt")
        try Data(repeating: 0, count: 16 * 1024 * 1024 + 1).write(to: large)
        try Data("small".utf8).write(to: small)
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        XCTAssertTrue(board.writeObjects([large as NSURL, small as NSURL]))
        let markdown = try XCTUnwrap(c.importGoalLedgerPasteboard(goal.id, pasteboard: board))
        let directory = try c.goalLedgerAttachmentDirectory(goal.id)
        let attachments = LedgerMarkdown.attachmentPaths(in: markdown, directory: directory)
        XCTAssertEqual(attachments.count, 1)
        let attachment = try XCTUnwrap(attachments.first)
        XCTAssertEqual(markdown, "`\(large.path)`\n\n[small.txt](\(attachment.target))")
        XCTAssertEqual(try String(contentsOfFile: attachment.path, encoding: .utf8), "small")
    }

    @MainActor func testAttachmentRejectsFoldersAndInvalidImagesWithoutChangingDraft() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "keep draft"))
        XCTAssertThrowsError(try c.importGoalLedgerFile(goal.id, url: root))
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.setData(Data("invalid".utf8), forType: .png)
        XCTAssertThrowsError(try c.importGoalLedgerPasteboard(goal.id, pasteboard: board))
        XCTAssertEqual(c.goalLedgerDraft(goal.id).text, "keep draft")
    }
    #endif
    #if os(macOS)  // pasteboard, file types and image decoding: YmuxMac
    @MainActor func testImportedImageIsPortableAndSymlinkDestinationsAreRejected() throws {
        let (c, root, _, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        memset(bitmap.bitmapData!, 255, 16)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let markdown = try c.importGoalLedgerImage(goal.id, data: data)
        XCTAssertTrue(markdown.hasPrefix("![Image](assets/" + goal.id + "/"))
        let relative = String(markdown.dropFirst("![Image](".count).dropLast())
        c.flushLedgerExports()
        let base = try XCTUnwrap(c.goalLedgerURL(goal.id)).deletingLastPathComponent()
        XCTAssertNotNil(NSBitmapImageRep(data: try Data(contentsOf: base.appendingPathComponent(relative))))
        XCTAssertThrowsError(try c.importGoalLedgerImage(goal.id, data: Data("not an image".utf8)))
        let assets = base.appendingPathComponent("assets")
        try FileManager.default.removeItem(at: assets)
        try FileManager.default.createSymbolicLink(at: assets, withDestinationURL: root)
        XCTAssertThrowsError(try c.importGoalLedgerImage(goal.id, data: data))
        let document = root.appendingPathComponent("test.txt")
        try Data("test".utf8).write(to: document)
        XCTAssertThrowsError(try c.importGoalLedgerFile(goal.id, url: document))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(goal.id).path))
    }
    #endif
}

enum StoreReadback {
    static func snapshot(_ url: URL) throws -> Snapshot { try Store.readOnlySnapshot(url) }
}
