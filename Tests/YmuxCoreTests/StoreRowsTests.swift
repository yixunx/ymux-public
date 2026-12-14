import XCTest
import CSQLite
@testable import YmuxCore

/// Per-row storage (#121): saves write only changed rows, yet what's on disk
/// always reads back as exactly the saved workspace.
final class StoreRowsTests: XCTestCase {
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
    }
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-rows-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    private var url: URL { root.appendingPathComponent("ymux.sqlite") }

    private func goal(_ title: String) -> Goal {
        var goal = Goal(managerID: "", title: title)
        goal.projectIDs = []; goal.workState = "agent"; goal.automaticOwner = false; goal.requiresHumanCompletion = false
        goal.ledgerEntries = []; goal.ledgerDirectory = root.appendingPathComponent(goal.id).path
        return goal
    }
    private func entry(_ body: String, id: String = UUID().uuidString) -> GoalLedgerEntry {
        GoalLedgerEntry(id: id, author: "You", authorID: "human", kind: "reply", body: body, createdAt: Date(timeIntervalSinceReferenceDate: 1000))
    }
    private func assertSame(_ a: Snapshot, _ b: Snapshot, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(String(decoding: try StoreRows.encoder.encode(a), as: UTF8.self), String(decoding: try StoreRows.encoder.encode(b), as: UTF8.self), message, file: file, line: line)
    }
    private func sql(_ sql: String) throws {
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw YmuxError.message(String(cString: sqlite3_errmsg(db))) }
    }

    /// Random edits of every kind, each saved incrementally and read back.
    /// After a failed save, the next one must still bring disk up to date.
    func testRandomEditsSaveIncrementallyAndReadBackExactly() throws {
        var rng = Generator(state: 121)
        var state: Snapshot
        var failures = 0
        do {
        let store = try Store(url: url)
        store.checksInvariants = false // duplicate IDs below are deliberate
        state = try store.load()
        for step in 0..<400 {
            for _ in 0..<Int.random(in: 1...4, using: &rng) {
                switch Int.random(in: 0..<14, using: &rng) {
                case 0: state.sessions.append(Session(projectID: "/p", title: "S\(step)", workspace: "/p"))
                case 1: if !state.sessions.isEmpty { state.sessions.remove(at: Int.random(in: 0..<state.sessions.count, using: &rng)) }
                case 2: if !state.sessions.isEmpty { state.sessions[Int.random(in: 0..<state.sessions.count, using: &rng)].latestOutput = "out \(step)" }
                case 3: state.sessions.shuffle(using: &rng)
                case 4: state.goals!.append(goal("G\(step)"))
                case 5: if !state.goals!.isEmpty { state.goals!.remove(at: Int.random(in: 0..<state.goals!.count, using: &rng)) }
                case 6, 7: if !state.goals!.isEmpty { state.goals![Int.random(in: 0..<state.goals!.count, using: &rng)].ledgerEntries!.append(entry("E\(step)")) }
                case 8:
                    let i = Int.random(in: 0..<max(1, state.goals!.count), using: &rng)
                    if state.goals!.indices.contains(i), let n = state.goals![i].ledgerEntries?.count, n > 0 {
                        let j = Int.random(in: 0..<n, using: &rng)
                        if Bool.random(using: &rng) { state.goals![i].ledgerEntries![j].body = "edited \(step)" } else { state.goals![i].ledgerEntries!.insert(entry("mid \(step)"), at: j) }
                    }
                case 9: if let i = state.goals!.indices.randomElement(using: &rng), !(state.goals![i].ledgerEntries ?? []).isEmpty { state.goals![i].ledgerEntries!.removeFirst() }
                case 10: state.toolResults["call-\(Int.random(in: 0..<30, using: &rng))"] = Bool.random(using: &rng) ? "pending" : "{\"ok\":\(step)}"
                case 11: if let key = state.toolResults.keys.randomElement(using: &rng) { state.toolResults[key] = nil }
                case 12: state.receipts.append(ActionReceipt(sessionID: "s", operation: "turn/start", detail: "R\(step)")); state.receipts = Array(state.receipts.suffix(12))
                default:
                    // Duplicate IDs must survive as separate items.
                    if let i = state.goals!.indices.randomElement(using: &rng), let first = state.goals![i].ledgerEntries?.first { state.goals![i].ledgerEntries!.append(entry("dup \(step)", id: first.id)) }
                    state.settings.model = "m\(step)"
                }
            }
            if step % 37 == 5 {
                try sql("CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END")
                XCTAssertThrowsError(try store.save(state))
                try sql("DROP TRIGGER fail_save")
                failures += 1
                continue
            }
            try store.save(state)
            try assertSame(try Store.readOnlySnapshot(url), state, "step \(step)")
        }
        }
        XCTAssertGreaterThan(failures, 5)
        try assertSame(try Store(url: url).load(), state, "reopened")
    }

    /// Items changed in place (an agent's status, a goal's revision) write only their rows,
    /// before and after reopening, and what's on disk reads back in the list's order.
    func testChangesInPlaceWriteOnlyTheChangedRows() throws {
        var state: Snapshot
        do {
            let store = try Store(url: url)
            store.checksInvariants = false // the repeated ID below is deliberate
            state = try store.load()
            state.sessions = (0..<50).map { Session(projectID: "/p", title: "S\($0)", workspace: "/p") }
            state.sessions.append(state.sessions[3]) // keeps a row of its own
            state.goals = (0..<20).map { goal("G\($0)") }
            try store.save(state)
            state.sessions[10].latestOutput = "busy"; state.sessions[50].latestOutput = "repeat"
            state.goals![7].title = "Renamed"
            try store.save(state)
            XCTAssertEqual(store.lastSaveWrites, 3)
            try assertSame(try Store.readOnlySnapshot(url), state)
        }
        let store = try Store(url: url)
        store.checksInvariants = false
        try assertSame(try store.load(), state)
        state.sessions[0].latestOutput = "after reopening"; state.sessions[50].latestOutput = "again"; state.goals![19].title = "Last"
        try store.save(state)
        XCTAssertEqual(store.lastSaveWrites, 3, "with the keys and order of the rows on disk")
        try assertSame(try Store.readOnlySnapshot(url), state)
    }

    func testReopenedStoreLoadsTheSameWorkspaceAndAppendsWriteOneRow() throws {
        var state: Snapshot
        do {
            let store = try Store(url: url)
            state = try store.load()
            var big = goal("Large")
            big.ledgerEntries = (0..<2000).map { entry("Entry \($0)") }
            state.goals = [big, goal("Small")]
            state.sessions = (0..<50).map { Session(projectID: "/p", title: "S\($0)", workspace: "/p") }
            state.toolResults = Dictionary(uniqueKeysWithValues: (0..<200).map { ("call-\($0)", String(repeating: "r", count: 4000)) })
            try store.save(state)
        }
        let store = try Store(url: url)
        try assertSame(try store.load(), state)
        state.goals![0].ledgerEntries!.append(entry("New"))
        try store.save(state)
        XCTAssertEqual(store.lastSaveWrites, 1, "only the new entry")
        state.toolResults["call-new"] = "done"
        try store.save(state)
        XCTAssertEqual(store.lastSaveWrites, 1)
        state.sessions.removeFirst()
        try store.save(state)
        XCTAssertEqual(store.lastSaveWrites, 1, "dropping the first item keeps the others' order rows")
        try assertSame(try Store.readOnlySnapshot(url), state)
    }

    func testConversionBacksUpVerifiesAndBlocksOlderReleases() throws {
        var legacy = Snapshot(); legacy.settings.model = "kept"
        var g = goal("Converted"); g.ledgerEntries = [entry("one"), entry("two")]
        legacy.goals = [g]; legacy.sessions = [Session(projectID: "/p", title: "S", workspace: "/p")]
        legacy.toolResults = ["call": "result"]
        let text = try writeLegacy(legacy)

        do {
        let store = try Store(url: url)
        try assertSame(try store.load(), legacy)
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        XCTAssertEqual(try StoreRows.text(db, "SELECT data FROM legacy_state"), text, "the old value is kept")
        let stub = try XCTUnwrap(StoreRows.text(db, "SELECT data FROM state"))
        XCTAssertEqual(stub, StoreRows.stub)
        XCTAssertThrowsError(try Store.decodeLegacy(stub), "older releases run this check and refuse the store") { error in
            XCTAssertTrue(error.localizedDescription.contains("Unsupported ymux storage version"))
        }
        var backup: OpaquePointer?; defer { sqlite3_close(backup) }
        XCTAssertEqual(sqlite3_open_v2(url.path + ".pre-rows", &backup, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        XCTAssertEqual(try StoreRows.text(backup, "SELECT data FROM state"), text)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path + ".pre-rows")[.posixPermissions] as? Int, 0o600)

        }
        // Converted stores open directly, without another backup.
        let names = { try FileManager.default.contentsOfDirectory(atPath: self.root.path).filter { $0.contains("pre-rows") } }
        let again = try Store(url: url)
        try assertSame(try again.load(), legacy)
        XCTAssertEqual(try names(), ["ymux.sqlite.pre-rows"])
    }

    func testFailedConversionLeavesTheStoreUnchanged() throws {
        var legacy = Snapshot(); var g = goal("Unchanged"); g.ledgerEntries = [entry("one")]; legacy.goals = [g]
        let text = try writeLegacy(legacy)
        do {
            let store = try Store(url: url)
            try sql("CREATE TRIGGER fail_convert BEFORE INSERT ON items WHEN NEW.kind LIKE 'ledger:%' BEGIN SELECT RAISE(ABORT,'fixture'); END")
            XCTAssertThrowsError(try store.load()) { error in XCTAssertTrue(error.localizedDescription.contains("Nothing was changed")) }
            var db: OpaquePointer?; defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            XCTAssertEqual(try StoreRows.text(db, "SELECT data FROM state"), text)
            XCTAssertNil(try StoreRows.text(db, "SELECT value FROM meta WHERE key='layout'"))
            XCTAssertEqual(try StoreRows.text(db, "SELECT count(*) FROM items"), "0")
            try sql("DROP TRIGGER fail_convert")
        }
        let store = try Store(url: url)
        try assertSame(try store.load(), legacy)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("pre-rows") }.count, 2, "an earlier backup is never replaced")
    }

    func testInconsistentRowsAreRefused() throws {
        do { let store = try Store(url: url); var state = try store.load(); state.goals = [goal("G")]; try store.save(state) }
        try sql("INSERT INTO items(kind,key,seq,data) VALUES('ledger:missing','x',0,'{}')")
        XCTAssertThrowsError(try Store(url: url).load()) { error in XCTAssertTrue(error.localizedDescription.contains("inconsistent")) }
    }

    @discardableResult private func writeLegacy(_ snapshot: Snapshot) throws -> String {
        let text = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE state (id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL)", nil, nil, nil) == SQLITE_OK else { throw YmuxError.message("fixture") }
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        sqlite3_prepare_v2(db, "INSERT INTO state(id,data) VALUES(1,?)", -1, &statement, nil)
        sqlite3_bind_text(statement, 1, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw YmuxError.message("fixture") }
        return text
    }
}

extension StoreRowsTests {
    /// Waiting saves coalesce into the newest snapshot: an older one is never
    /// written over a newer one, every caller's event is kept, and a durable
    /// caller resumes once a snapshot containing its change is on disk.
    @MainActor func testQueuedSavesCoalesceIntoTheNewestSnapshot() async throws {
        let url = root.appendingPathComponent("ymux.sqlite")
        let store = try Store(url: url)
        var older = try store.load(); older.settings.model = "older"
        var newer = older; newer.settings.model = "newer"
        store.saveInBackground(older, event: "background") { _ in XCTFail("background save failed") }
        try await store.saveDurably(newer, event: "durable")
        XCTAssertEqual(try Store.readOnlySnapshot(url).settings.model, "newer")
        store.saveInBackground(older, event: "late") { _ in XCTFail("background save failed") }
        try store.save(newer, event: "sync")
        store.flush()
        XCTAssertEqual(try Store.readOnlySnapshot(url).settings.model, "newer", "a waiting older snapshot must not be written after a newer one")
        var db: OpaquePointer?; defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        XCTAssertEqual(try StoreRows.text(db, "SELECT group_concat(detail, ',') FROM (SELECT detail FROM events ORDER BY id)"), "background,durable,late,sync")
    }
}
