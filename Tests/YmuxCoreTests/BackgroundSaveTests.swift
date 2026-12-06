import XCTest
import CSQLite
@testable import YmuxCore

/// Background saves keep typing responsive in large workspaces without losing
/// ordering, events or newer drafts (#116).
final class BackgroundSaveTests: XCTestCase {
    private func store() throws -> (Store, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (try Store(url: dir.appendingPathComponent("ymux.sqlite")), dir)
    }
    private func snapshot(_ title: String) -> Snapshot {
        var snapshot = Snapshot(); snapshot.sessions = [Session(projectID: "p", title: title, workspace: "/tmp")]
        return snapshot
    }
    private func events(_ url: URL) -> [String] {
        var db: OpaquePointer?, statement: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_prepare_v2(db, "SELECT detail FROM events ORDER BY id", -1, &statement, nil) == SQLITE_OK else { return [] }
        var details: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { details.append(String(cString: sqlite3_column_text(statement, 0))) }
        return details
    }
    func testLaterSynchronousSaveWinsAndKeepsEveryEvent() throws {
        let (store, dir) = try store(); defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<20 { store.saveInBackground(snapshot("Background \(n)"), event: "background.\(n)") { XCTFail("\($0)") } }
        try store.save(snapshot("Latest"), event: "sync")
        store.flush()
        XCTAssertEqual(try store.load().sessions.first?.title, "Latest")
        let recorded = events(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(Set(recorded), Set((0..<20).map { "background.\($0)" } + ["sync"]))
        XCTAssertEqual(recorded.last, "sync")
    }
    func testDurableSaveIsOnDiskWhenItReturns() async throws {
        let (store, dir) = try store(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.saveDurably(snapshot("Durable"), event: "tool.requested")
        XCTAssertEqual(try store.load().sessions.first?.title, "Durable")
        XCTAssertEqual(events(dir.appendingPathComponent("ymux.sqlite")), ["tool.requested"])
    }
    func testOlderStateSaveKeepsANewerDraft() throws {
        let (store, dir) = try store(); defer { try? FileManager.default.removeItem(at: dir) }
        var draft = NewGoalDraft(); draft.title = "Typed after the snapshot"
        store.saveInBackground(snapshot("Before draft"), event: nil) { XCTFail("\($0)") }
        store.saveDraftsInBackground(StoredDrafts(goalLedgerDrafts: nil, newGoalDraft: draft)) { XCTFail("\($0)") }
        store.flush()
        let loaded = try store.load()
        XCTAssertEqual(loaded.sessions.first?.title, "Before draft")
        XCTAssertEqual(loaded.newGoalDraft, draft)
    }
}
