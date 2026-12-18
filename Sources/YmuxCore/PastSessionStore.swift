import Foundation
import CSQLite

/// A conversation with the goal manager or quick chat that isn't the current one (#479): what
/// the Past Sessions tab lists. Its messages, and what's needed to resume it, stay in
/// `PastSessionStore` until it's opened or restored.
public struct PastSession: Codable, Equatable, Identifiable, Sendable {
    /// The conversation's own ID, which it keeps when it's restored and saved again.
    public var id: String
    public var kind: SessionDiscussionKind
    /// The ymux session it belonged to.
    public var sessionID: String
    /// The provider's conversation.
    public var threadID: String
    public var provider: AgentProvider
    /// Nil when it isn't known (one read from a provider's transcript may not say).
    public var model: ModelChoice?
    /// From the user's first message.
    public var title: String
    public var projectID: String
    public var projectName: String
    public var startedAt: Date
    public var lastUsedAt: Date
    /// How many messages it has, without ymux's status lines.
    public var messages: Int
    /// What its text and attachments take on disk.
    public var bytes: Int
    /// Read from the provider's transcript (a conversation from before ymux kept them), so it has
    /// the messages and final answers but no attachments or status lines.
    public var fromTranscript: Bool?
    public init(id: String, kind: SessionDiscussionKind, sessionID: String, threadID: String, provider: AgentProvider, model: ModelChoice?, title: String,
                projectID: String, projectName: String, startedAt: Date, lastUsedAt: Date, messages: Int, bytes: Int = 0, fromTranscript: Bool? = nil) {
        self.id = id; self.kind = kind; self.sessionID = sessionID; self.threadID = threadID; self.provider = provider; self.model = model; self.title = title
        self.projectID = projectID; self.projectName = projectName; self.startedAt = startedAt; self.lastUsedAt = lastUsedAt
        self.messages = messages; self.bytes = bytes; self.fromTranscript = fromTranscript
    }
}

/// A conversation a search found, and where: the first message that has the words.
public struct PastSessionMatch: Equatable, Sendable, Identifiable {
    public var id: String
    /// Nil when only the title or project name matches.
    public var entryID: String?
    public var excerpt: DiscussionSearch.Excerpt?
    public init(id: String, entryID: String? = nil, excerpt: DiscussionSearch.Excerpt? = nil) { self.id = id; self.entryID = entryID; self.excerpt = excerpt }
}

/// What a conversation needs to continue, besides its messages.
struct PastSessionBinding: Codable {
    /// The ymux session as it was while this was its conversation.
    var session: Session?
    /// `ManagerDiscussion.relabeledEntries`.
    var relabeledEntries: [GoalLedgerEntry]?
}

/// The saved conversations, in their own file (`past-sessions.sqlite`) beside the workspace's.
///
/// They aren't part of `Snapshot`: the workspace is compared and encoded at every save, and that
/// must not grow with each conversation kept. Nothing here is read until the tab is opened.
/// An older ymux leaves the file alone.
///
/// Saving waits for the disk, as a saved workspace does. Reading and searching have their own
/// connection and queue, so a search doesn't hold up a save.
public final class PastSessionStore: @unchecked Sendable {
    public static let fileName = "past-sessions.sqlite"
    private let url: URL
    private let writing = DispatchQueue(label: "dev.yixunx.ymux.past-sessions.write")
    private let reading = DispatchQueue(label: "dev.yixunx.ymux.past-sessions.read", qos: .userInitiated)
    private var writer: OpaquePointer?, reader: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Opens nothing yet: the file is made by the first save.
    public init(url: URL) { self.url = url }
    deinit { sqlite3_close(writer); sqlite3_close(reader) }

    // MARK: Writing

    /// Adds a conversation, or replaces it when it was saved before.
    func save(_ session: PastSession, binding: PastSessionBinding, entries: [GoalLedgerEntry]) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let bindingData = try encoder.encode(binding)
        let rows = try entries.map { entry -> (body: String, data: Data) in
            var rest = entry; rest.body = ""
            return (entry.body, try encoder.encode(rest))
        }
        var session = session
        session.bytes += rows.reduce(0) { $0 + $1.body.utf8.count + $1.data.count }
        let info = try encoder.encode(session)
        try writing.sync {
            let db = try openWriter()
            try transaction(db) {
                try run(db, "DELETE FROM entries WHERE session=?") { bind($0, 1, session.id) }
                try run(db, "INSERT INTO sessions(id,kind,used,info,binding) VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET kind=excluded.kind, used=excluded.used, info=excluded.info, binding=excluded.binding") {
                    bind($0, 1, session.id); bind($0, 2, session.kind.rawValue); sqlite3_bind_double($0, 3, session.lastUsedAt.timeIntervalSince1970); bind($0, 4, info); bind($0, 5, bindingData)
                }
                try statement(db, "INSERT INTO entries(session,seq,body,data) VALUES(?,?,?,?)") { insert in
                    for (index, row) in rows.enumerated() {
                        sqlite3_reset(insert)
                        bind(insert, 1, session.id); sqlite3_bind_int64(insert, 2, Int64(index)); bind(insert, 3, row.body); bind(insert, 4, row.data)
                        guard sqlite3_step(insert) == SQLITE_DONE else { throw failure(db) }
                    }
                }
                try note([session.threadID], db)
            }
        }
    }
    /// For fixtures: one conversation with its messages, which can be read but has nothing to resume.
    public func save(_ session: PastSession, of conversation: Session?, entries: [GoalLedgerEntry]) throws {
        try save(session, binding: PastSessionBinding(session: conversation), entries: entries)
    }

    /// Remembers provider conversations that shouldn't be looked up again.
    func noteThreads(_ threads: [String]) throws {
        try writing.sync { let db = try openWriter(); try transaction(db) { try note(threads, db) } }
    }
    private func note(_ threads: [String], _ db: OpaquePointer?) throws {
        for thread in threads where !thread.isEmpty { try run(db, "INSERT OR IGNORE INTO threads(id) VALUES(?)") { bind($0, 1, thread) } }
    }
    /// Deletes conversations and returns their messages.
    func delete(_ ids: [String]) throws -> [GoalLedgerEntry] {
        guard exists else { return [] }
        return try writing.sync {
            let db = try openWriter()
            var entries: [GoalLedgerEntry] = []
            try transaction(db) {
                for id in ids {
                    entries += try read(db, id)
                    try run(db, "DELETE FROM entries WHERE session=?") { bind($0, 1, id) }
                    try run(db, "DELETE FROM sessions WHERE id=?") { bind($0, 1, id) }
                }
            }
            // Gives the space back, so that what the tab says is freed is.
            sqlite3_exec(db, "PRAGMA incremental_vacuum; PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
            return entries
        }
    }

    // MARK: Reading

    /// Newest first.
    public func sessions(_ kind: SessionDiscussionKind) throws -> [PastSession] {
        try reading.sync {
            guard let db = try openReader() else { return [] }
            return try list(db, kind)
        }
    }
    private func list(_ db: OpaquePointer?, _ kind: SessionDiscussionKind) throws -> [PastSession] {
        var found: [PastSession] = []
        let decoder = JSONDecoder()
        try statement(db, "SELECT info FROM sessions WHERE kind=? ORDER BY used DESC, rowid DESC") { query in
            bind(query, 1, kind.rawValue)
            // One this version can't read stays in the file.
            while sqlite3_step(query) == SQLITE_ROW { if let session = try? decoder.decode(PastSession.self, from: data(query, 0)) { found.append(session) } }
        }
        return found
    }
    /// Its messages, oldest first.
    public func entries(_ id: String) throws -> [GoalLedgerEntry] {
        try reading.sync { guard let db = try openReader() else { return [] }; return try read(db, id) }
    }
    func session(_ id: String) throws -> (session: PastSession, binding: PastSessionBinding, entries: [GoalLedgerEntry])? {
        try reading.sync {
            guard let db = try openReader() else { return nil }
            var found: (PastSession, PastSessionBinding)?
            try statement(db, "SELECT info, binding FROM sessions WHERE id=?") { query in
                bind(query, 1, id)
                if sqlite3_step(query) == SQLITE_ROW {
                    found = (try JSONDecoder().decode(PastSession.self, from: data(query, 0)), (try? JSONDecoder().decode(PastSessionBinding.self, from: data(query, 1))) ?? PastSessionBinding())
                }
            }
            guard let found else { return nil }
            return (found.0, found.1, try read(db, id))
        }
    }
    /// Which of `threads` have been saved or looked up, also those deleted since.
    func knownThreads(_ threads: [String]) throws -> Set<String> {
        try reading.sync {
            guard let db = try openReader() else { return [] }
            var known = Set<String>()
            try statement(db, "SELECT 1 FROM threads WHERE id=?") { query in
                for thread in threads {
                    sqlite3_reset(query); bind(query, 1, thread)
                    if sqlite3_step(query) == SQLITE_ROW { known.insert(thread) }
                }
            }
            return known
        }
    }
    /// The conversations that contain `query`, newest first, with the rules of a discussion's own
    /// find (`DiscussionSearch`). Reads each one's messages up to the first that matches.
    public func search(_ kind: SessionDiscussionKind, query: String, isCancelled: @escaping () -> Bool = { false }) throws -> [PastSessionMatch] {
        guard !query.isEmpty else { return [] }
        return try reading.sync {
            guard !isCancelled(), let db = try openReader() else { return [] }
            let needle = DiscussionSearch.TextQuery(query)
            var matches: [PastSessionMatch] = []
            try statement(db, "SELECT body, data FROM entries WHERE session=? ORDER BY seq") { rows in
                for session in try list(db, kind) {
                    if isCancelled() { matches = []; return }
                    sqlite3_reset(rows); bind(rows, 1, session.id)
                    var match: PastSessionMatch?
                    while match == nil, sqlite3_step(rows) == SQLITE_ROW {
                        guard let bytes = sqlite3_column_text(rows, 0) else { continue }
                        let text = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(rows, 0)))
                        guard needle.mayBeIn(text), let excerpt = needle.excerpt(in: String(decoding: text, as: UTF8.self)),
                              let entry = try? JSONDecoder().decode(GoalLedgerEntry.self, from: data(rows, 1)), entry.deletedAt == nil else { continue }
                        match = PastSessionMatch(id: session.id, entryID: entry.id, excerpt: excerpt)
                    }
                    if match == nil, needle.isIn(session.title) || needle.isIn(session.projectName) { match = PastSessionMatch(id: session.id) }
                    if let match { matches.append(match) }
                }
            }
            return matches
        }
    }
    /// The messages of every saved conversation that link files or show apps, for telling which
    /// files a deleted one leaves unused.
    func linkingBodies(_ kind: SessionDiscussionKind) throws -> [String] {
        try reading.sync {
            guard let db = try openReader() else { return [] }
            var bodies: [String] = []
            try statement(db, "SELECT e.body FROM entries e JOIN sessions s ON s.id=e.session WHERE s.kind=? AND instr(e.body,'assets/')>0") { query in
                bind(query, 1, kind.rawValue)
                while sqlite3_step(query) == SQLITE_ROW { if let text = sqlite3_column_text(query, 0) { bodies.append(String(cString: text)) } }
            }
            return bodies
        }
    }
    /// Runs `work` off the caller's thread.
    func background<T: Sendable>(_ work: @escaping @Sendable (PastSessionStore) throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { [self] in try work(self) }.value
    }

    // MARK: SQLite

    private var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    private func openWriter() throws -> OpaquePointer? {
        if let writer { return writer }
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { sqlite3_close(db); throw YmuxError.message("Cannot open \(url.lastPathComponent)") }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, """
            PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, kind TEXT NOT NULL, used REAL NOT NULL, info TEXT NOT NULL, binding TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS entries (session TEXT NOT NULL, seq INTEGER NOT NULL, body TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY(session, seq));
            CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY);
            """, nil, nil, nil) == SQLITE_OK else { defer { sqlite3_close(db) }; throw failure(db) }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        writer = db
        return db
    }
    /// Nil while nothing was ever saved.
    private func openReader() throws -> OpaquePointer? {
        if let reader { return reader }
        guard exists else { return nil }
        // Makes sure the tables are there, also if an earlier process stopped while making them.
        try writing.sync { _ = try openWriter() }
        var db: OpaquePointer?
        // Without SQLITE_OPEN_READONLY, which can't open a WAL database that has no `-shm` file yet.
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { sqlite3_close(db); throw YmuxError.message("Cannot open \(url.lastPathComponent)") }
        sqlite3_busy_timeout(db, 5000)
        reader = db
        return db
    }
    private func read(_ db: OpaquePointer?, _ id: String) throws -> [GoalLedgerEntry] {
        var entries: [GoalLedgerEntry] = []
        let decoder = JSONDecoder()
        try statement(db, "SELECT body, data FROM entries WHERE session=? ORDER BY seq") { query in
            bind(query, 1, id)
            while sqlite3_step(query) == SQLITE_ROW {
                guard var entry = try? decoder.decode(GoalLedgerEntry.self, from: data(query, 1)) else { continue }
                entry.body = String(decoding: data(query, 0), as: UTF8.self)
                entries.append(entry)
            }
        }
        return entries
    }
    private func failure(_ db: OpaquePointer?) -> Error { YmuxError.message("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
    private func transaction(_ db: OpaquePointer?, _ body: () throws -> Void) throws {
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw failure(db) }
        do {
            try body()
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw failure(db) }
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
    }
    private func statement(_ db: OpaquePointer?, _ sql: String, _ use: (OpaquePointer?) throws -> Void) throws {
        var prepared: OpaquePointer?; defer { sqlite3_finalize(prepared) }
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK else { throw failure(db) }
        try use(prepared)
    }
    private func run(_ db: OpaquePointer?, _ sql: String, _ values: (OpaquePointer?) -> Void) throws {
        try statement(db, sql) { values($0); guard sqlite3_step($0) == SQLITE_DONE else { throw failure(db) } }
    }
    private func bind(_ statement: OpaquePointer?, _ index: Int32, _ text: String) {
        // With its length: a message can hold a NUL, which would end a C string early.
        var text = text
        _ = text.withUTF8 { bytes in bytes.withMemoryRebound(to: CChar.self) { sqlite3_bind_text(statement, index, $0.baseAddress ?? UnsafePointer(bitPattern: 1), Int32($0.count), Self.transient) } }
    }
    private func bind(_ statement: OpaquePointer?, _ index: Int32, _ data: Data) { bind(statement, index, String(decoding: data, as: UTF8.self)) }
    private func data(_ statement: OpaquePointer?, _ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}
