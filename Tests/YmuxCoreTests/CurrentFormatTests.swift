import XCTest
import CSQLite
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import YmuxCore

final class CurrentFormatTests: XCTestCase {
    struct Fixture {
        let root: URL, data: URL, backup: URL
        var snapshot: Snapshot
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-current-" + UUID().uuidString).resolvingSymlinksInPath()
            data = root.appendingPathComponent("data"); backup = root.appendingPathComponent("backup")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            let project = root.appendingPathComponent("projects/work")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let migrationID = UUID().uuidString
            var owner = Session(projectID: project.path, title: "Saved owner", workspace: project.path, manager: true, readOnly: true)
            owner.threadID = "historical-owner"; owner.toolCatalogVersion = nil
            var worker = Session(projectID: project.path, title: "Saved worker", workspace: project.path)
            worker.threadID = "historical-worker"; worker.parentID = owner.id; worker.toolCatalogVersion = nil
            var files: [MigrationFile] = []
            for item in [owner, worker] {
                let relative = "migration-history/\(migrationID)/\(item.id)/README.md"
                let path = data.appendingPathComponent(relative)
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "Saved immutable conversation".write(to: path, atomically: true, encoding: .utf8)
                files.append(MigrationFile(path: relative, source: nil, sha256: try Fixture.hash(path)))
            }
            owner.retiredAt = Date(); owner.archived = true; owner.activity = "History"
            owner.savedHistoryPath = data.appendingPathComponent("migration-history/\(migrationID)/\(owner.id)").path
            worker.retiredAt = Date(); worker.archived = true; worker.activity = "History"
            worker.savedHistoryPath = data.appendingPathComponent("migration-history/\(migrationID)/\(worker.id)").path
            let backupFile = backup.appendingPathComponent("original.json")
            // Archives are opaque history; the current app must not decode or normalize them.
            try "unversioned original bytes".write(to: backupFile, atomically: true, encoding: .utf8)
            let manifest = backup.appendingPathComponent("manifest.json")
            try JSONEncoder().encode([MigrationFile(path: "original.json", source: nil, sha256: try Fixture.hash(backupFile))]).write(to: manifest)
            var goal = Goal(managerID: owner.id, title: "Preserved goal")
            goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
            goal.ledgerDirectory = data.appendingPathComponent("ledgers/" + goal.id).path
            goal.ledgerEntries = [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Preserved discussion")]
            worker.goalID = goal.id
            snapshot = Snapshot(); snapshot.settings.projectRoot = project.deletingLastPathComponent().path
            snapshot.settings.model = "preserved-model"; snapshot.sessions = [owner, worker]; snapshot.goals = [goal]
            snapshot.workspaceBindings = [project.path: [project.path]]; snapshot.goalOrder = [goal.id]
            snapshot.goalPinnedSessionIDs = [goal.id: worker.id]; snapshot.projectIcons = [project.path: "folder"]
            snapshot.goalLedgerDrafts = [goal.id: GoalLedgerDraft(text: "Unsent draft")]
            snapshot.toolResults = ["settled": "preserved response"]
            var receipt = ActionReceipt(sessionID: owner.id, operation: "turn/start", detail: "Unresolved historical outcome")
            receipt.state = "Unknown"; snapshot.receipts = [receipt]
            snapshot.migration = CompletedMigration(id: migrationID, completedAt: Date(), backupPath: backup.path, backupManifestSHA256: try Fixture.hash(manifest), retiredSessionIDs: [owner.id, worker.id], historyFiles: files, missingNativeHistory: [worker.id], retiredCoordination: MigrationRetirementCounts(disconnectedSessions: 2, messages: 1, goalReviews: 1, humanReplies: 0, unresolvedReceipts: 1))
            try save()
        }
        static func hash(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() }
        /// Writes the fixture as a layout-1 store, as releases before per-row storage
        /// did, so each read exercises the checks and conversion an upgrade runs.
        func save() throws {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: data.appendingPathComponent("ymux.sqlite" + suffix)) }
            for backup in (try? FileManager.default.contentsOfDirectory(atPath: data.path)) ?? [] where backup.hasPrefix("ymux.sqlite.pre-rows") { try FileManager.default.removeItem(at: data.appendingPathComponent(backup)) }
            var db: OpaquePointer?; defer { sqlite3_close(db) }
            guard sqlite3_open(data.appendingPathComponent("ymux.sqlite").path, &db) == SQLITE_OK,
                  sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE state (id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL); CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, time REAL NOT NULL, detail TEXT NOT NULL); CREATE TABLE drafts (id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL); INSERT INTO events(time,detail) VALUES(0,'fixture')", nil, nil, nil) == SQLITE_OK else { throw YmuxError.message("Fixture database") }
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
            guard sqlite3_prepare_v2(db, "INSERT INTO state(id,data) VALUES(1,?)", -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Fixture database") }
            sqlite3_bind_text(statement, 1, json, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(statement) == SQLITE_DONE else { throw YmuxError.message("Fixture database") }
        }
        func read() throws -> Snapshot { try Store(url: data.appendingPathComponent("ymux.sqlite")).load() }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
        func sql(_ sql: String) throws -> String {
            var db: OpaquePointer?; defer { sqlite3_close(db) }
            guard sqlite3_open(data.appendingPathComponent("ymux.sqlite").path, &db) == SQLITE_OK else { throw YmuxError.message("Fixture database") }
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Fixture SQL") }
            let result = sqlite3_step(statement)
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw YmuxError.message("Fixture write") }
            return sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
        }
    }
    func testCurrentRoundTripPreservesMigratedHistoryAndOtherSavedData() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(f.read()), try encoder.encode(f.snapshot))
        XCTAssertEqual(try f.read().migration?.retiredCoordination?.unresolvedReceipts, 1)
        XCTAssertEqual(try f.read().migration?.missingNativeHistory.count, 1)
        XCTAssertEqual(try f.read().receipts[0].state, "Unknown")
    }
    func testUnversionedNullFutureAndInvalidVersionsAreRejectedWithoutChangingSavedState() throws {
        for version in ["{}", "{\"storageVersion\":null}", "{\"storageVersion\":999}", "{\"storageVersion\":true}", "{\"storageVersion\":1.5}"] {
            let f = try Fixture(); defer { f.cleanup() }
            _ = try f.sql("UPDATE state SET data='\(version)'")
            let before = try f.sql("SELECT data FROM state"), events = try f.sql("SELECT count(*) FROM events")
            XCTAssertThrowsError(try f.read())
            XCTAssertEqual(try f.sql("SELECT data FROM state"), before)
            XCTAssertEqual(try f.sql("SELECT count(*) FROM events"), events)
        }
    }
    func testMissingCurrentFieldsAndOldExecutableCatalogAreRejected() throws {
        for path in ["$.goals", "$.supervisorUpdates", "$.goals[0].projectIDs", "$.goals[0].workState", "$.goals[0].automaticOwner", "$.goals[0].requiresHumanCompletion", "$.goals[0].ledgerEntries", "$.goals[0].ledgerDirectory"] {
            let f = try Fixture(); defer { f.cleanup() }
            _ = try f.sql("UPDATE state SET data=json_remove(data,'\(path)')")
            XCTAssertThrowsError(try f.read(), path)
        }
        var f = try Fixture(); defer { f.cleanup() }
        f.snapshot.sessions[0].retiredAt = nil; f.snapshot.sessions[0].archived = false
        try f.save(); XCTAssertThrowsError(try f.read())
        f.snapshot.sessions[0].toolCatalogVersion = SnapshotFormat.catalogVersion
        try f.save(); XCTAssertNoThrow(try f.read())
    }
    @MainActor func testHeldStoresAreRejectedBeforeCoordinatorStartsAndRemainUnchanged() throws {
        for status in ["active", "snoozed", "done"] {
            let f = try Fixture(); defer { f.cleanup() }
            _ = try f.sql("UPDATE state SET data=json_set(data,'$.goals[0].migrationHeld',json('true'),'$.goals[0].status','\(status)')")
            let before = try f.sql("SELECT data FROM state"), events = try f.sql("SELECT count(*) FROM events")
            XCTAssertThrowsError(try Coordinator(directory: f.data)) { error in
                XCTAssertTrue(error.localizedDescription.contains("v0.53.0"))
                XCTAssertTrue(error.localizedDescription.contains("Resume after migration"))
            }
            XCTAssertEqual(try f.sql("SELECT data FROM state"), before)
            XCTAssertEqual(try f.sql("SELECT count(*) FROM events"), events)
        }
    }
    func testResolvedHoldMarkersLoadAndDisappearOnNormalSave() throws {
        for value in ["false", "null"] {
            let f = try Fixture(); defer { f.cleanup() }
            _ = try f.sql("UPDATE state SET data=json_set(data,'$.goals[0].migrationHeld',json('\(value)'))")
            let loaded = try f.read()
            try Store(url: f.data.appendingPathComponent("ymux.sqlite")).save(loaded)
            XCTAssertEqual(try f.sql("SELECT json_type(data,'$.migrationHeld') FROM items WHERE kind='goal'"), "")
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(try encoder.encode(f.read()), try encoder.encode(f.snapshot))
        }
    }
    @MainActor func testSavedHistoryOpensAndRejectsMissingOrEscapingPaths() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let c = try Coordinator(directory: f.data), id = f.snapshot.sessions[0].id
        let path = try c.savedHistoryDirectory(id)
        XCTAssertEqual(path.path, f.snapshot.sessions[0].savedHistoryPath)
        XCTAssertEqual(try String(contentsOf: path.appendingPathComponent("README.md")), "Saved immutable conversation")
        c.state.sessions[0].savedHistoryPath = f.backup.path
        XCTAssertThrowsError(try c.savedHistoryDirectory(id))
        c.state.sessions[0].savedHistoryPath = path.path
        try FileManager.default.removeItem(at: path)
        XCTAssertThrowsError(try c.savedHistoryDirectory(id))
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: f.backup)
        XCTAssertThrowsError(try c.savedHistoryDirectory(id))
        XCTAssertEqual(try String(contentsOf: f.backup.appendingPathComponent("original.json")), "unversioned original bytes")
    }
    func testStoreRequiresExclusiveOwnership() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let owner = try Store(url: f.data.appendingPathComponent("ymux.sqlite"))
        try withExtendedLifetime(owner) { XCTAssertThrowsError(try Store(url: f.data.appendingPathComponent("ymux.sqlite"))) }
    }
    @MainActor func testV53ResumedOwnerWithOmittedFalseStandaloneSurvivesReloadWithoutDuplication() async throws {
        var f = try Fixture(); defer { f.cleanup() }
        let goal = f.snapshot.goals![0], old = f.snapshot.sessions[0]
        var owner = Session(projectID: old.projectID, title: "Current owner", workspace: old.workspace, manager: true)
        owner.threadID = "current-thread"; owner.activity = "Idle"
        owner.standalone = nil // v0.53 createSession omitted false; this is a valid managed session.
        owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        f.snapshot.sessions.append(owner)
        f.snapshot.goals![0].managerID = owner.id; f.snapshot.goals![0].coordinatorGeneration = 1
        try f.save()
        let c = try Coordinator(directory: f.data); c.discoverProjects()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, owner.id)
        XCTAssertEqual(c.state.sessions.count, 3)
        XCTAssertEqual(c.goalLedger(goal.id).first?.body, "Preserved discussion")
    }
    @MainActor func testRetiredSessionsStayReadOnlyWhileNormalOwnerSetupCreatesCurrentOwner() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let c = try Coordinator(directory: f.data); c.discoverProjects()
        let old = c.state.sessions, goalID = c.state.goals![0].id
        XCTAssertTrue(c.goalIsEffectivelyActive(c.state.goals![0]))
        XCTAssertThrowsError(try c.archive(old[0].id))
        XCTAssertThrowsError(try ControlPolicy.validate(session: old[1], expectedRevision: old[1].revision, caller: "human"))
        do { try await c.refresh(old[0].id); XCTFail("Retired refresh") } catch {}
        do { try await c.prepareTerminal(old[0].id); XCTFail("Retired terminal") } catch {}
        c.observe("turn/started", ["threadId": old[0].threadID, "turn": ["id": "late"]])
        XCTAssertNil(c.state.sessions[0].activeTurn)
        let peer = try WebSocketFixture(threadLifecycle: true); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goalID)
        XCTAssertEqual(c.state.sessions.count, 3)
        let fresh = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(fresh.threadID, old[0].threadID); XCTAssertEqual(fresh.toolCatalogVersion, SnapshotFormat.catalogVersion)
        XCTAssertTrue(fresh.readOnly); XCTAssertNil(fresh.parentID)
        XCTAssertEqual(fresh.standalone, false)
        let reopened = try Store(url: f.root.appendingPathComponent("reopen.sqlite"))
        try reopened.save(c.state)
        XCTAssertEqual(try reopened.load().sessions.last?.id, fresh.id)
        XCTAssertTrue(c.state.supervisorUpdates?.isEmpty == true)
        XCTAssertEqual(c.state.sessions[1].parentID, old[1].parentID)
        XCTAssertEqual(c.state.receipts.first?.state, "Unknown")
        XCTAssertEqual(c.goalLedger(goalID).first?.body, "Preserved discussion")
    }
}
