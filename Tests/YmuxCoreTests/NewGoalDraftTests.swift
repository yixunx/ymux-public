import XCTest
#if os(macOS)
import AppKit
import YmuxMac
#endif
#if canImport(Combine)
import Combine
#endif
import CSQLite
@testable import YmuxCore

final class NewGoalDraftTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-new-goal-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/test")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path
        c.state.settings.executable = root.appendingPathComponent("offline").path
        c.discoverProjects()
        return (c, root, project.path)
    }
    @MainActor func testDraftTypingIsCoalescedWithoutPublishingAndSurvivesRestart() async throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var publications = 0
        let subscription = c.objectWillChange.sink { publications += 1 }; defer { subscription.cancel() }
        var draft = NewGoalDraft(project: project); draft.title = "New idea"; draft.workState = "human"; draft.humanAction = "Review"
        for i in 1...80 { draft.detail += "\(i)中文 "; c.stageNewGoalDraft(draft) }
        XCTAssertEqual(publications, 0)
        try await Task.sleep(for: .milliseconds(650))
        let snapshot = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.newGoalDraft, draft)
        XCTAssertTrue((snapshot.goals ?? []).isEmpty)
        XCTAssertTrue(snapshot.receipts.isEmpty)
        let restart = root.appendingPathComponent("restart")
        try FileManager.default.createDirectory(at: restart, withIntermediateDirectories: true)
        do { let store = try Store(url: restart.appendingPathComponent("ymux.sqlite")); try store.save(snapshot) }
        let restored = try Coordinator(directory: restart)
        XCTAssertEqual(restored.newGoalDraft(), draft)
    }
    @MainActor func testFreshDraftLetsTheLeadAgentChooseEvenWithASelectedProject() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(c.projects.contains { $0.id == project })
        c.ui.selectedProjectPath = project
        XCTAssertEqual(c.newGoalDraft().project, "")
        var draft = NewGoalDraft(project: project); draft.title = "Chosen explicitly"
        c.stageNewGoalDraft(draft)
        XCTAssertEqual(c.newGoalDraft().project, project, "An unfinished draft keeps its explicit choice")
    }
    @MainActor func testNewGoalInProjectReplacesTheUnfinishedDraft() async throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var old = NewGoalDraft(); old.title = "Half-written"; old.detail = "Old context"; old.newProject = true
        let source = root.appendingPathComponent("old.txt"); try Data("old".utf8).write(to: source)
        old.detail += "\n\n" + (try LedgerAttachments.file(source, directory: c.newGoalDraftDirectory(old), namespace: old.id))
        c.stageNewGoalDraft(old)
        let requests = c.ui.newGoalRequest
        try c.ui.openNewGoal(project: project)
        let fresh = c.newGoalDraft()
        XCTAssertEqual(c.ui.newGoalRequest, requests + 1)
        XCTAssertNotEqual(fresh.id, old.id)
        XCTAssertEqual(fresh.project, project)
        XCTAssertEqual(fresh.title, ""); XCTAssertEqual(fresh.detail, ""); XCTAssertNil(fresh.newProject)
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.newGoalDraftDirectory(old).path), "The replaced draft's attachments are removed")
        try await Task.sleep(for: .milliseconds(650))
        let snapshot = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(snapshot.newGoalDraft, fresh, "The fresh draft is what a restart restores")
    }
    @MainActor func testNewProjectRequestReachesTheRoutingOwnerUntilAProjectIsSet() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(); draft.title = "Start a garden journal"; draft.newProject = true
        c.stageNewGoalDraft(draft)
        let goal = try c.createGoal(from: draft)
        XCTAssertEqual(goal.newProjectRequested, true)
        XCTAssertEqual(c.goalInfo(goal)["new_project_requested"] as? Bool, true)
        XCTAssertTrue(c.state.goals![0].reviewReason.contains("new_project_requested"))
        try c.setGoalProjects(goal.id, projectIDs: [project], expectedRevision: c.state.goals![0].revision)
        XCTAssertEqual(c.goalInfo(c.state.goals![0])["new_project_requested"] as? Bool, false, "Once routed, the request no longer applies")
        var chosen = NewGoalDraft(project: project); chosen.title = "Explicit project wins"; chosen.newProject = true
        c.stageNewGoalDraft(chosen)
        XCTAssertNil(try c.createGoal(from: chosen).newProjectRequested)
    }
    @MainActor func testLateEditOfACreatedDraftDoesNotBringItBack() async throws {
        let (c, root, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(); draft.title = "Done already"; draft.detail = "Old context"; draft.workState = "human"; draft.humanAction = "Check it"
        c.stageNewGoalDraft(draft)
        _ = try c.createGoal(from: draft)
        // The page's text field commits its value as the page closes (#141).
        draft.humanAction = "Check it"; c.stageNewGoalDraft(draft)
        draft.detail += " more"; c.stageNewGoalDraft(draft)
        let fresh = c.newGoalDraft()
        XCTAssertNotEqual(fresh.id, draft.id); XCTAssertEqual(fresh.title, ""); XCTAssertEqual(fresh.detail, "")
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertNil(try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite")).newGoalDraft)
        var next = fresh; next.title = "Next idea"; c.stageNewGoalDraft(next)
        XCTAssertEqual(c.newGoalDraft(), next, "A fresh draft is still saved")
    }
    @MainActor func testCreationPromotesImagesAndFilesAtomicallyAndClearsDraft() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(project: project); draft.title = "Rich description"; draft.workState = "human"; draft.humanAction = "Review"
        let source = root.appendingPathComponent("中文 notes.txt"); try Data("attachment text".utf8).write(to: source)
        let file = try LedgerAttachments.file(source, directory: c.newGoalDraftDirectory(draft), namespace: draft.id)
        #if os(macOS)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        #else
        let png = LinuxTestAttachments.png
        #endif
        let image = try LedgerAttachments.image(png, directory: c.newGoalDraftDirectory(draft), namespace: draft.id)
        draft.detail = "# Context\n\n**Bold**\n\n" + file + "\n\n" + image
        c.stageNewGoalDraft(draft)
        let goal = try c.createGoal(from: draft)
        XCTAssertEqual(c.goalLedger(goal.id).first?.body, draft.detail)
        let base = try XCTUnwrap(c.goalLedgerURL(goal.id)).deletingLastPathComponent()
        for markdown in [file, image] {
            let relative = String(markdown.split(separator: "(").last!.dropLast())
            XCTAssertTrue(FileManager.default.fileExists(atPath: base.appendingPathComponent(relative).path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.newGoalDraftDirectory(draft).path))
        let snapshot = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertNil(snapshot.newGoalDraft)
        XCTAssertEqual(snapshot.goals?.count, 1)
        XCTAssertTrue(snapshot.receipts.isEmpty)
        XCTAssertThrowsError(try c.createGoal(from: draft), "Repeated submit must not create a second goal")
        XCTAssertEqual(c.state.goals?.count, 1)
    }
    @MainActor func testFailedValidationRetainsDraftAndDoesNotCreateGoal() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(project: project); draft.title = "Retry"; draft.detail = String(repeating: "x", count: 8001)
        c.stageNewGoalDraft(draft); try c.flushGoalLedgerDrafts()
        XCTAssertFalse(draft.canCreate); XCTAssertThrowsError(try c.createGoal(from: draft))
        XCTAssertEqual(c.newGoalDraft(), draft); XCTAssertTrue((c.state.goals ?? []).isEmpty)
        draft.detail = "Valid"; draft.modelSelection = "missing-model"; c.stageNewGoalDraft(draft)
        XCTAssertThrowsError(try c.createGoal(from: draft)); XCTAssertEqual(c.newGoalDraft(), draft)
    }
    @MainActor func testFailedAttachmentPromotionPreservesDraftThenCanRetry() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(project: project); draft.title = "Retry attachment"; draft.workState = "human"; draft.humanAction = "Review"
        let source = root.appendingPathComponent("evidence.txt"); try Data("original".utf8).write(to: source)
        draft.detail = try LedgerAttachments.file(source, directory: c.newGoalDraftDirectory(draft), namespace: draft.id)
        c.stageNewGoalDraft(draft); try c.flushGoalLedgerDrafts()
        let blocked = URL(fileURLWithPath: project).appendingPathComponent("_ymux")
        try Data("not a directory".utf8).write(to: blocked)
        XCTAssertThrowsError(try c.createGoal(from: draft))
        XCTAssertTrue((c.state.goals ?? []).isEmpty); XCTAssertEqual(c.newGoalDraft(), draft)
        try FileManager.default.removeItem(at: blocked)
        XCTAssertNoThrow(try c.createGoal(from: draft))
    }
    @MainActor func testDiscardClearsOnlyTheCurrentDraft() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(project: project); draft.title = "Discard me"
        c.stageNewGoalDraft(draft)
        let unrelated = c.directory.appendingPathComponent("keep.txt"); try Data("keep".utf8).write(to: unrelated)
        try c.discardNewGoalDraft()
        XCTAssertEqual(c.newGoalDraft().title, "")
        XCTAssertNil(try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite")).newGoalDraft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }
    @MainActor func testCommitFailureRestoresDraftAndRetryDoesNotDuplicateGoal() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(project: project); draft.title = "Save retry"; draft.workState = "human"; draft.humanAction = "Review"
        c.stageNewGoalDraft(draft); try c.flushGoalLedgerDrafts()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(c.directory.appendingPathComponent("ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_new_goal BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END; CREATE TRIGGER fail_new_goal_insert BEFORE INSERT ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try c.createGoal(from: draft))
        XCTAssertEqual(c.newGoalDraft(), draft); XCTAssertTrue((c.state.goals ?? []).isEmpty)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_new_goal; DROP TRIGGER fail_new_goal_insert", nil, nil, nil), SQLITE_OK)
        XCTAssertNoThrow(try c.createGoal(from: draft)); XCTAssertEqual(c.state.goals?.count, 1)
        XCTAssertNil(try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite")).newGoalDraft)
    }
    @MainActor func testDraftAttachmentSymlinksCannotBePromoted() throws {
        let (c, root, project) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var draft = NewGoalDraft(project: project); draft.title = "Symlink"; draft.workState = "human"; draft.humanAction = "Review"
        c.stageNewGoalDraft(draft)
        let assets = c.newGoalDraftDirectory(draft).appendingPathComponent("assets/" + draft.id)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("private.txt"); try Data("not an attachment".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: assets.appendingPathComponent("link.txt"), withDestinationURL: source)
        XCTAssertThrowsError(try c.createGoal(from: draft))
        XCTAssertEqual(c.newGoalDraft(), draft); XCTAssertTrue((c.state.goals ?? []).isEmpty)
    }

}
