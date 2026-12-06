import Foundation
import CSQLite
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct StoredDrafts: Codable, Equatable {
    public var goalLedgerDrafts: [String: GoalLedgerDraft]?
    public var newGoalDraft: NewGoalDraft?
    public init(goalLedgerDrafts: [String: GoalLedgerDraft]?, newGoalDraft: NewGoalDraft?) {
        self.goalLedgerDrafts = goalLedgerDrafts; self.newGoalDraft = newGoalDraft
    }
}

// Snapshots are plain values; the store's queue writes them on another thread.
extension Snapshot: @unchecked Sendable {}

public final class Store: @unchecked Sendable {
    private var db: OpaquePointer?
    private var lockFD: Int32 = -1
    private let url: URL
    // Every database write runs on this queue, so background saves keep their order
    // relative to synchronous ones. Encoding a large workspace takes tens of
    // milliseconds, which stalls typing when done on the main thread (#116).
    private let queue = DispatchQueue(label: "dev.yixunx.ymux.store")
    private let pendingLock = NSLock()
    /// The rows on disk, so a save writes only what changed (#121). Nil when
    /// unknown, which makes the next save rewrite every row. Used on `queue` only.
    private var written: StoreRows.Saved?
    /// Rows written by the last save, for tests.
    public private(set) var lastSaveWrites = 0
    #if DEBUG
    /// Off only in tests of raw storage, which save deliberately broken workspaces.
    var checksInvariants = true
    /// Discussions whose entry IDs were last checked unique; used on `queue` only.
    private var checkedLedgers: [String: [GoalLedgerEntry]?] = [:]
    #endif
    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if canImport(Darwin)
        lockFD = open(url.path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        #else
        // Linux has no O_EXLOCK; take the same flock(2) lock after opening.
        lockFD = open(url.path + ".lock", O_CREAT | O_RDWR | O_NONBLOCK, 0o600)
        if lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) != 0 { close(lockFD); lockFD = -1 }
        #endif
        guard lockFD >= 0 else { throw YmuxError.message("Another ymux instance owns this data directory, or it is not writable") }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw YmuxError.message("Cannot open ymux database") }
        try execute("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS state (id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL); CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY AUTOINCREMENT, time REAL NOT NULL, detail TEXT NOT NULL); CREATE TABLE IF NOT EXISTS drafts (id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL); CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS items (kind TEXT NOT NULL, key TEXT NOT NULL, seq INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(kind, key)); INSERT OR IGNORE INTO meta(key,value) VALUES('saves','0');")
    }
    deinit { sqlite3_close(db); if lockFD >= 0 { close(lockFD) } }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw YmuxError.message("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
    }
    public func load() throws -> Snapshot {
        try queue.sync {
            var snapshot: Snapshot
            if let saved = try readRows() {
                snapshot = saved.snapshot; written = saved.saved
            } else if let legacy = try StoreRows.text(db, "SELECT data FROM state WHERE id=1") {
                snapshot = try Self.decodeLegacy(legacy)
                try SnapshotFormat.validateCurrent(snapshot)
                written = try convert(legacy, snapshot)
            } else {
                // A new store. Its first save writes every row and marks the layout.
                snapshot = Snapshot(); snapshot.storageVersion = SnapshotFormat.version
                if let drafts = try loadDrafts() { snapshot.goalLedgerDrafts = drafts.goalLedgerDrafts; snapshot.newGoalDraft = drafts.newGoalDraft }
                return snapshot
            }
            try SnapshotFormat.validateCurrent(snapshot)
            if let drafts = try loadDrafts() { snapshot.goalLedgerDrafts = drafts.goalLedgerDrafts; snapshot.newGoalDraft = drafts.newGoalDraft }
            return snapshot
        }
    }
    private func readRows() throws -> (snapshot: Snapshot, saved: StoreRows.Saved)? {
        try execute("BEGIN")
        defer { try? execute("COMMIT") }
        return try StoreRows.read(db)
    }
    /// Decodes a layout-1 `state` value, rejecting data this release can't use
    /// before decoding the live model.
    static func decodeLegacy(_ text: String) throws -> Snapshot {
        let data = Data(text.utf8)
        // Reject unfinished recovery before decoding the live model. This old marker
        // never enters scheduling and is not emitted by current saves.
        struct Envelope: Decodable {
            struct GoalRecovery: Decodable { let migrationHeld: Bool? }
            let storageVersion: Int?
            let goals: [GoalRecovery]?
        }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard let version = envelope.storageVersion else { throw YmuxError.message(SnapshotFormat.bridgeInstruction) }
        guard version == SnapshotFormat.version else { throw YmuxError.message("Unsupported ymux storage version. Use a matching release; this app will not overwrite the data.") }
        guard envelope.goals?.contains(where: { $0.migrationHeld == true }) != true else {
            throw YmuxError.message(SnapshotFormat.unfinishedRecoveryInstruction)
        }
        return try JSONDecoder().decode(Snapshot.self, from: data)
    }
    /// Converts a layout-1 store to per-row storage (#121). First copies the
    /// whole database to a backup and checks the copy. Then, in one
    /// transaction, writes the rows, moves the old value to `legacy_state`,
    /// stubs the `state` row and reads everything back; it commits only if the
    /// read-back workspace equals the original, so the store is either fully
    /// converted or unchanged.
    private func convert(_ legacy: String, _ snapshot: Snapshot) throws -> StoreRows.Saved {
        let backup = try backUp(expecting: legacy)
        try execute("BEGIN IMMEDIATE")
        do {
            let plan = try StoreRows.plan(snapshot, against: nil)
            try apply(plan)
            try execute("CREATE TABLE IF NOT EXISTS legacy_state (id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL)")
            try write("INSERT OR REPLACE INTO legacy_state(id,data) VALUES(1,?)", legacy)
            try write("UPDATE state SET data=? WHERE id=1", StoreRows.stub)
            try execute("INSERT OR REPLACE INTO meta(key,value) VALUES('layout','\(StoreRows.layout)')")
            guard let check = try StoreRows.read(db), check.saved.rows == plan.saved.rows, try StoreRows.same(check.snapshot, snapshot) else {
                throw YmuxError.message("the converted data did not read back identically")
            }
            try execute("COMMIT")
            return plan.saved
        } catch {
            try? execute("ROLLBACK")
            throw YmuxError.message("Cannot convert ymux data to per-row storage: \(error.localizedDescription). Nothing was changed; a backup is at \(backup.path).")
        }
    }
    /// Copies the database next to it before conversion and checks the copy
    /// holds the same workspace. Never replaces an earlier backup.
    private func backUp(expecting legacy: String) throws -> URL {
        var backup = URL(fileURLWithPath: url.path + ".pre-rows")
        if FileManager.default.fileExists(atPath: backup.path) {
            backup = URL(fileURLWithPath: url.path + ".pre-rows-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
        }
        try write("VACUUM INTO ?", backup.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        var copy: OpaquePointer?; defer { sqlite3_close(copy) }
        guard sqlite3_open_v2(backup.path, &copy, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              try StoreRows.text(copy, "SELECT data FROM state WHERE id=1") == legacy else {
            throw YmuxError.message("Cannot verify the backup at \(backup.path); ymux data was not converted.")
        }
        return backup
    }
    /// Reads the saved workspace without taking ownership of the directory, for
    /// checking what's on disk while the app runs (the perf probe's consistency check).
    public static func readOnlySnapshot(_ url: URL) throws -> Snapshot {
        var db: OpaquePointer?
        // Read-write without create: a read-only connection can't open a WAL
        // database whose shared-memory file doesn't exist yet. This runs no writes;
        // closing it may checkpoint the WAL, which doesn't change the data.
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { sqlite3_close(db); throw YmuxError.message("Cannot open ymux database") }
        defer { sqlite3_close(db) }
        // One read transaction, so a save in progress can't be seen half applied.
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw YmuxError.message("Cannot read ymux database") }
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        let hasRows = try StoreRows.text(db, "SELECT name FROM sqlite_master WHERE type='table' AND name='meta'") != nil
        var snapshot: Snapshot
        if hasRows, let saved = try StoreRows.read(db) { snapshot = saved.snapshot }
        else if let legacy = try StoreRows.text(db, "SELECT data FROM state WHERE id=1") { snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(legacy.utf8)) }
        else { snapshot = Snapshot() }
        if let drafts = try StoreRows.text(db, "SELECT data FROM drafts WHERE id=1").map({ try JSONDecoder().decode(StoredDrafts.self, from: Data($0.utf8)) }) {
            snapshot.goalLedgerDrafts = drafts.goalLedgerDrafts; snapshot.newGoalDraft = drafts.newGoalDraft
        }
        return snapshot
    }
    /// Drafts saved since the last full save. Every full save folds them back into the workspace.
    private func loadDrafts() throws -> StoredDrafts? {
        try StoreRows.text(db, "SELECT data FROM drafts WHERE id=1").map { try JSONDecoder().decode(StoredDrafts.self, from: Data($0.utf8)) }
    }
    /// Every saved trigger version, in the order they were proposed. They live in their own
    /// table, outside the workspace rows, so an older version that doesn't know them still opens
    /// the data and leaves them as they are.
    public func loadTriggers() throws -> [TriggerVersion] {
        try queue.sync {
            try execute("CREATE TABLE IF NOT EXISTS triggers (id TEXT NOT NULL, version TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY(id, version))")
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT data FROM triggers", -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Cannot read triggers") }
            var versions: [TriggerVersion] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                let bytes = sqlite3_column_blob(statement, 0), count = Int(sqlite3_column_bytes(statement, 0))
                let data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
                // A row this version can't read stays on disk untouched.
                if let version = try? JSONDecoder().decode(TriggerVersion.self, from: data) { versions.append(version) }
            }
            return versions.sorted { ($0.proposedAt, $0.version) < ($1.proposedAt, $1.version) }
        }
    }
    /// Writes one trigger version before returning. Approval decisions must not be lost.
    public func saveTrigger(_ version: TriggerVersion) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(version), as: UTF8.self)
        try queue.sync {
            try execute("CREATE TABLE IF NOT EXISTS triggers (id TEXT NOT NULL, version TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY(id, version))")
            try withStatement("INSERT INTO triggers(id,version,data) VALUES(?,?,?) ON CONFLICT(id,version) DO UPDATE SET data=excluded.data") { statement in
                sqlite3_bind_text(statement, 1, version.triggerID, -1, Self.transient)
                sqlite3_bind_text(statement, 2, version.version, -1, Self.transient)
                sqlite3_bind_text(statement, 3, json, -1, Self.transient)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw YmuxError.message("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
            }
        }
    }
    /// Typing autosaves only the drafts, so its cost doesn't grow with the whole workspace.
    public func saveDrafts(_ drafts: StoredDrafts) throws {
        let json = String(decoding: try JSONEncoder().encode(drafts), as: UTF8.self)
        try queue.sync { try write("INSERT INTO drafts(id,data) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data", json) }
    }
    /// Typing autosaves drafts; waiting for a state save in progress would delay keystrokes.
    /// A state snapshot taken before these drafts is written first, so it can't delete them.
    public func saveDraftsInBackground(_ drafts: StoredDrafts, failed: @escaping @Sendable (Error) -> Void) {
        queue.async { [self] in
            do { try write("INSERT INTO drafts(id,data) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data", String(decoding: try JSONEncoder().encode(drafts), as: UTF8.self)) }
            catch { failed(error) }
        }
    }
    /// Saves before returning. Its snapshot is the newest, so it also completes
    /// every save still waiting.
    public func save(_ snapshot: Snapshot, event: String? = nil) throws {
        try queue.sync {
            let waiting = takePending()
            do { try commit(snapshot, events: (waiting?.events ?? []) + (event.map { [$0] } ?? [])) }
            catch { waiting?.finish(error); throw error }
            waiting?.finish(nil)
        }
    }
    /// Saves without blocking the caller. Saves that arrive while one is being written
    /// are coalesced into the latest snapshot; their events are all recorded.
    public func saveInBackground(_ snapshot: Snapshot, event: String? = nil, failed: @escaping @Sendable (Error) -> Void) {
        enqueue(snapshot, event: event) { $0.failures.append(failed) }
    }
    /// Saves off the caller's thread and resumes once the snapshot, or a newer one
    /// that contains it, is on disk. Bursts of these (agents' tool calls) share commits,
    /// so a synchronous save never waits behind a long queue of them (#121).
    public func saveDurably(_ snapshot: Snapshot, event: String? = nil) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            enqueue(snapshot, event: event) { $0.waiters.append(done) }
        }
    }
    /// Waits for background saves to finish.
    public func flush() { queue.sync {} }
    /// Saves waiting to be written. Snapshots are taken in order on the main actor,
    /// so the latest contains every earlier one's changes and one commit completes them all.
    private struct Pending {
        var snapshot: Snapshot
        var events: [String] = []
        var waiters: [CheckedContinuation<Void, Error>] = []
        var failures: [@Sendable (Error) -> Void] = []
        func finish(_ error: Error?) {
            for waiter in waiters { if let error { waiter.resume(throwing: error) } else { waiter.resume() } }
            if let error { for failed in failures { failed(error) } }
        }
    }
    private var pending: Pending?
    private func enqueue(_ snapshot: Snapshot, event: String?, _ add: (inout Pending) -> Void) {
        pendingLock.lock()
        let scheduled = pending != nil
        var next = pending ?? Pending(snapshot: snapshot)
        next.snapshot = snapshot
        if let event { next.events.append(event) }
        add(&next)
        pending = next
        pendingLock.unlock()
        guard !scheduled else { return }
        queue.async { [self] in
            guard let waiting = takePending() else { return }
            do { try commit(waiting.snapshot, events: waiting.events); waiting.finish(nil) } catch { waiting.finish(error) }
        }
    }
    private func takePending() -> Pending? {
        pendingLock.lock(); defer { pendingLock.unlock() }
        let taken = pending; pending = nil
        return taken
    }
    private func commit(_ snapshot: Snapshot, events: [String]) throws {
        guard snapshot.storageVersion == SnapshotFormat.version else { throw YmuxError.message("Unsupported ymux storage version") }
        #if DEBUG
        // Debug and test builds check the workspace's structure on every save (#121),
        // here on the store's queue so the check doesn't slow the main thread.
        let problems = checksInvariants ? snapshot.violations { goal in checkedLedgers[goal.id] != goal.ledgerEntries } : []
        if !problems.isEmpty { assertionFailure("Workspace invariants violated: " + problems.joined(separator: "; ")) }
        checkedLedgers = Dictionary((snapshot.goals ?? []).map { ($0.id, $0.ledgerEntries) }, uniquingKeysWith: { a, _ in a })
        #endif
        let plan = try StoreRows.plan(snapshot, against: written)
        try execute("BEGIN IMMEDIATE")
        do {
            if written == nil {
                // Rows on disk are unknown, or this replaces whatever the store held:
                // write every row and mark the layout, stubbing `state` for older releases.
                try execute("DELETE FROM items")
                try write("INSERT INTO state(id,data) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data", StoreRows.stub)
                try execute("INSERT OR REPLACE INTO meta(key,value) VALUES('layout','\(StoreRows.layout)')")
            }
            try apply(plan)
            // Every save updates this row, so tests can make saves fail with a trigger on it.
            try execute("UPDATE meta SET value=CAST(value AS INTEGER)+1 WHERE key='saves'")
            try execute("DELETE FROM drafts")
            for event in events { try write("INSERT INTO events(time,detail) VALUES(strftime('%s','now'),?)", event) }
            if !events.isEmpty { try execute("DELETE FROM events WHERE id NOT IN (SELECT id FROM events ORDER BY id DESC LIMIT 2000)") }
            try execute("COMMIT")
        } catch {
            // After a rollback the rows on disk are the ones before this save.
            // If the rollback itself failed they are unknown, so rewrite them all next time.
            if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) != SQLITE_OK && sqlite3_get_autocommit(db) == 0 { written = nil }
            throw error
        }
        written = plan.saved
        lastSaveWrites = plan.upserts.count + plan.deletes.count
    }
    private func apply(_ plan: StoreRows.Plan) throws {
        try withStatement("INSERT INTO items(kind,key,seq,data) VALUES(?,?,?,?) ON CONFLICT(kind,key) DO UPDATE SET seq=excluded.seq, data=excluded.data") { statement in
            for (kind, key, row) in plan.upserts {
                sqlite3_reset(statement)
                sqlite3_bind_text(statement, 1, kind, -1, Self.transient)
                sqlite3_bind_text(statement, 2, key, -1, Self.transient)
                sqlite3_bind_int64(statement, 3, row.seq)
                _ = row.data.withUnsafeBytes { sqlite3_bind_text(statement, 4, $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count), Self.transient) }
                guard sqlite3_step(statement) == SQLITE_DONE else { throw YmuxError.message("Cannot persist ymux state: \(String(cString: sqlite3_errmsg(db)))") }
            }
        }
        try withStatement("DELETE FROM items WHERE kind=? AND key=?") { statement in
            for (kind, key) in plan.deletes {
                sqlite3_reset(statement)
                sqlite3_bind_text(statement, 1, kind, -1, Self.transient)
                sqlite3_bind_text(statement, 2, key, -1, Self.transient)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw YmuxError.message("Cannot persist ymux state: \(String(cString: sqlite3_errmsg(db)))") }
            }
        }
        for kind in plan.deletedKinds { try write("DELETE FROM items WHERE kind=?", kind) }
    }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private func withStatement(_ sql: String, _ body: (OpaquePointer?) throws -> Void) throws {
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Cannot prepare state write") }
        try body(statement)
    }
    private func write(_ sql: String, _ value: String) throws {
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Cannot prepare state write") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, value, -1, transient)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw YmuxError.message("Cannot persist ymux state: \(String(cString: sqlite3_errmsg(db)))") }
    }
}
