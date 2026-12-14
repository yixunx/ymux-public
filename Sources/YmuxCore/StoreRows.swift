import Foundation
import CSQLite

/// How the workspace is laid out in SQLite (#121).
///
/// Layout 1 kept the whole `Snapshot` as one JSON value in `state`, so every
/// save rewrote all of it. Layout 2 keeps one row per session, goal, discussion
/// entry, receipt and tool result in `items`, plus one `root` row for the rest,
/// and a save writes only the rows whose JSON changed. A converted store keeps
/// its layout-1 value in `legacy_state` and replaces the `state` row with a
/// stub that older releases refuse to open, so they never run on stale data.
enum StoreRows {
    static let layout = 2
    static let stub = #"{"storageVersion":2,"layout":"rows","note":"This ymux data uses per-row storage. Open it with ymux 0.81.0 or later."}"#

    struct Row: Equatable {
        var seq: Int64
        var data: Data
    }
    /// Rows by kind, then key.
    typealias Table = [String: [String: Row]]
    /// What's on disk: the rows, and the values they encode, so a save can
    /// compare values instead of re-encoding every unchanged item.
    struct Saved {
        var rows: Table = [:]
        /// By kind: `Items<T>` for a list, `[String: String]` for tool results.
        var values: [String: Any] = [:]
    }
    struct Items<T> {
        var list: [T]
        var byKey: [String: T]
        /// The last item's `seq`.
        var last: Int64
        /// Each item's key, in order, when they are the ones `keys(_:)` gives and their rows'
        /// `seq`s rise in that order: a save that changes items in place then keeps every row's
        /// key and `seq`. Nil when the rows on disk say otherwise.
        var keys: [String]? = nil
    }

    struct Plan {
        var saved = Saved()
        var upserts: [(kind: String, key: String, row: Row)] = []
        var deletes: [(kind: String, key: String)] = []
        var deletedKinds: [String] = []
    }

    static func ledgerKind(_ goalID: String) -> String { "ledger:" + goalID }

    static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys; return encoder }()

    /// The rows for `snapshot`, and the writes that turn `old` into them.
    /// `old` nil means what's on disk is unknown, so every row is written.
    static func plan(_ snapshot: Snapshot, against old: Saved?) throws -> Plan {
        var plan = Plan()
        let previous = old ?? Saved()

        var root = snapshot
        root.sessions = []; root.receipts = []; root.toolResults = [:]
        root.goals = snapshot.goals.map { _ in [] }
        let rootRow = Row(seq: 0, data: try encoder.encode(root))
        plan.saved.rows["root"] = ["": rootRow]
        if previous.rows["root"]?[""] != rootRow { plan.upserts.append(("root", "", rootRow)) }

        try list("session", snapshot.sessions, old: previous, into: &plan)
        try list("receipt", snapshot.receipts, old: previous, into: &plan)
        try tools(snapshot.toolResults, old: previous, into: &plan)
        var goals: [Goal] = []
        for goal in snapshot.goals ?? [] {
            var row = goal
            row.ledgerEntries = goal.ledgerEntries.map { _ in [] }
            goals.append(row)
            if let entries = goal.ledgerEntries { try list(ledgerKind(goal.id), entries, old: previous, into: &plan) }
        }
        try list("goal", goals, old: previous, into: &plan)
        // Whole kinds that no longer exist, such as a deleted goal's discussion.
        for kind in previous.rows.keys where plan.saved.rows[kind] == nil { plan.deletedKinds.append(kind) }
        return plan
    }

    /// Item keys: IDs, with a suffix for any repeat so a duplicate ID can't
    /// overwrite another item.
    static func keys<T: Identifiable>(_ items: [T]) -> [String] where T.ID == String {
        var used = Set<String>(); used.reserveCapacity(items.count)
        return items.map { item in
            var key = item.id, n = 1
            while used.contains(key) { n += 1; key = "\(item.id)#\(n)" }
            used.insert(key)
            return key
        }
    }

    /// Plans a list. `seq` keeps its order: an item keeps its saved `seq` while
    /// that still sorts after the item before it, so appending, or dropping
    /// items from the front, rewrites nothing else.
    private static func list<T: Codable & Equatable & Identifiable>(_ kind: String, _ items: [T], old: Saved, into plan: inout Plan) throws where T.ID == String {
        guard !items.isEmpty else { return }
        let saved = old.rows[kind] ?? [:]
        let before = old.values[kind] as? Items<T>
        // The same array as last time: nothing to compare.
        if let before, items.withUnsafeBufferPointer({ a in before.list.withUnsafeBufferPointer { a.baseAddress == $0.baseAddress && a.count == $0.count } }) {
            plan.saved.rows[kind] = saved; plan.saved.values[kind] = before
            return
        }
        // The same items in the same places, some of them changed (an agent's status, a goal's
        // revision), the common change to sessions and goals: compare each with the one in its
        // place and write those that changed, without rebuilding the others' rows.
        if let before, let keys = before.keys, items.count == before.list.count, zip(items, before.list).allSatisfy({ $0.id == $1.id }) {
            let changed = items.indices.filter { items[$0] != before.list[$0] }
            if changed.allSatisfy({ saved[keys[$0]] != nil }) {
                var rows = saved, byKey = before.byKey
                for i in changed {
                    let key = keys[i], previous = rows[key]!
                    let row = Row(seq: previous.seq, data: try encoder.encode(items[i]))
                    rows[key] = row; byKey[key] = items[i]
                    if previous != row { plan.upserts.append((kind, key, row)) }
                }
                plan.saved.rows[kind] = rows; plan.saved.values[kind] = Items(list: items, byKey: byKey, last: before.last, keys: keys)
                return
            }
        }
        if let before, before.list == items {
            plan.saved.rows[kind] = saved; plan.saved.values[kind] = before
            return
        }
        // Appending, the common change to a long discussion: write only the new
        // items, without rebuilding the rows of the ones before them.
        if let before, items.count > before.list.count, items.starts(with: before.list) {
            var rows = saved, byKey = before.byKey, last = before.last, keys = before.keys
            for item in items[before.list.count...] {
                var key = item.id, n = 1
                while rows[key] != nil { n += 1; key = "\(item.id)#\(n)" }
                last += 1
                let row = Row(seq: last, data: try encoder.encode(item))
                rows[key] = row; byKey[key] = item
                keys?.append(key)
                plan.upserts.append((kind, key, row))
            }
            plan.saved.rows[kind] = rows; plan.saved.values[kind] = Items(list: items, byKey: byKey, last: last, keys: keys)
            return
        }
        var rows: [String: Row] = [:]; rows.reserveCapacity(items.count)
        var byKey: [String: T] = [:]; byKey.reserveCapacity(items.count)
        var last: Int64 = -1
        let keys = keys(items)
        for (key, item) in zip(keys, items) {
            let previous = saved[key]
            let seq = previous.map { $0.seq > last ? $0.seq : last + 1 } ?? last + 1
            last = seq
            let data: Data
            if let previous, before?.byKey[key] == item { data = previous.data } else { data = try encoder.encode(item) }
            let row = Row(seq: seq, data: data)
            rows[key] = row; byKey[key] = item
            if previous != row { plan.upserts.append((kind, key, row)) }
        }
        for key in saved.keys where rows[key] == nil { plan.deletes.append((kind, key)) }
        plan.saved.rows[kind] = rows; plan.saved.values[kind] = Items(list: items, byKey: byKey, last: last, keys: keys)
    }

    private static func tools(_ results: [String: String], old: Saved, into plan: inout Plan) throws {
        guard !results.isEmpty else { return }
        let saved = old.rows["tool"] ?? [:]
        let before = old.values["tool"] as? [String: String]
        if let before, before == results {
            plan.saved.rows["tool"] = saved; plan.saved.values["tool"] = before
            return
        }
        var rows: [String: Row] = [:]; rows.reserveCapacity(results.count)
        for (key, value) in results {
            let previous = saved[key]
            let row: Row
            if let previous, before?[key] == value { row = previous } else { row = Row(seq: 0, data: try encoder.encode(value)) }
            rows[key] = row
            if previous != row { plan.upserts.append(("tool", key, row)) }
        }
        for key in saved.keys where rows[key] == nil { plan.deletes.append(("tool", key)) }
        plan.saved.rows["tool"] = rows; plan.saved.values["tool"] = results
    }

    /// Reads every row in one read transaction, or nil when the store has no
    /// layout-2 data yet. Throws when rows don't form a valid workspace.
    static func read(_ db: OpaquePointer?) throws -> (snapshot: Snapshot, saved: Saved)? {
        func fail(_ detail: String) -> YmuxError { YmuxError.message("Saved ymux data is inconsistent (\(detail)); this app will not overwrite it.") }
        guard let layout = try text(db, "SELECT value FROM meta WHERE key='layout'") else { return nil }
        guard layout == String(Self.layout) else { throw YmuxError.message("Unsupported ymux storage layout. Use a matching release; this app will not overwrite the data.") }
        var table: Table = [:]
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT kind, key, seq, data FROM items", -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Cannot read ymux state") }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let kind = sqlite3_column_text(statement, 0), let key = sqlite3_column_text(statement, 1) else { throw YmuxError.message("Cannot read ymux state") }
            let bytes = sqlite3_column_blob(statement, 3), count = Int(sqlite3_column_bytes(statement, 3))
            let data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
            table[String(cString: kind), default: [:]][String(cString: key)] = Row(seq: sqlite3_column_int64(statement, 2), data: data)
        }
        guard let rootRow = table["root"]?[""], table["root"]?.count == 1 else { throw fail("no workspace row") }
        var snapshot = try JSONDecoder().decode(Snapshot.self, from: rootRow.data)
        guard snapshot.sessions.isEmpty, snapshot.receipts.isEmpty, snapshot.toolResults.isEmpty, snapshot.goals?.isEmpty ?? true else { throw fail("workspace row holds items") }
        var saved = Saved(rows: table)
        snapshot.sessions = try decode("session", table, into: &saved)
        snapshot.receipts = try decode("receipt", table, into: &saved)
        for (key, row) in table["tool"] ?? [:] { snapshot.toolResults[key] = try JSONDecoder().decode(String.self, from: row.data) }
        if !snapshot.toolResults.isEmpty { saved.values["tool"] = snapshot.toolResults }
        var goals: [Goal] = try decode("goal", table, into: &saved)
        var known: Set<String> = ["root", "session", "receipt", "tool", "goal"]
        for i in goals.indices where goals[i].ledgerEntries != nil {
            guard goals[i].ledgerEntries!.isEmpty else { throw fail("goal row holds discussion") }
            let kind = ledgerKind(goals[i].id)
            goals[i].ledgerEntries = try decode(kind, table, into: &saved)
            known.insert(kind)
        }
        if snapshot.goals != nil { snapshot.goals = goals } else if !goals.isEmpty { throw fail("goals without a goal list") }
        if let stray = table.keys.first(where: { !known.contains($0) }) { throw fail("unowned rows \(stray)") }
        return (snapshot, saved)
    }

    /// Decodes a kind's rows in `seq` order as one JSON array, which is much
    /// faster than decoding thousands of rows one by one, and records the
    /// values each row holds.
    private static func decode<T: Codable & Identifiable>(_ kind: String, _ table: Table, into saved: inout Saved) throws -> [T] where T.ID == String {
        guard let rows = table[kind], !rows.isEmpty else { return [] }
        let ordered = rows.sorted { $0.value.seq < $1.value.seq }
        var array = Data("[".utf8)
        for (n, row) in ordered.enumerated() {
            if n > 0 { array.append(contentsOf: ",".utf8) }
            array.append(row.value.data)
        }
        array.append(contentsOf: "]".utf8)
        let items = try JSONDecoder().decode([T].self, from: array)
        // Keys come from the stored rows, so a later save compares like with like.
        let stored = ordered.map(\.key)
        let rising = zip(ordered, ordered.dropFirst()).allSatisfy { $0.value.seq < $1.value.seq }
        saved.values[kind] = Items(list: items, byKey: Dictionary(zip(stored, items), uniquingKeysWith: { a, _ in a }), last: ordered.last!.value.seq,
                                   keys: rising && stored == keys(items) ? stored : nil)
        return items
    }

    static func text(_ db: OpaquePointer?, _ sql: String) throws -> String? {
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw YmuxError.message("Cannot read ymux state: \(String(cString: sqlite3_errmsg(db)))") }
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: bytes)
    }

    /// Two snapshots hold the same data.
    static func same(_ a: Snapshot, _ b: Snapshot) throws -> Bool { try encoder.encode(a) == encoder.encode(b) }
}
