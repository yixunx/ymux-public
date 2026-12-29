import XCTest
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A Codex app-server in the test process that keeps threads' turns and answers the history
/// requests ymux makes, the way codex-cli 0.174.0 does: `excludeTurns`, `thread/turns/list`
/// with `itemsView` full, summary (the first user message and the final agent message) or
/// notLoaded, and `thread/items/list` by turn with `deferOutput`. Like URLSession, a reply
/// larger than `limit` ends the connection with EMSGSIZE ("Message too long"). Every
/// `open` is a new connection, so a coordinator can reconnect to it.
final class HistoryCodex: @unchecked Sendable {
    let limit: Int
    private let lock = NSLock()
    private var turns: [String: [Object]] = [:]
    private var dropping: Set<String> = []
    private var refusing: Set<String> = []
    /// Codex in a restart drain exits once its last turn ends: the connection can close before
    /// the interrupt's reply is sent.
    var closesOnInterrupt = false
    /// The connection goes while a turn's items are read.
    var closesOnItems = false
    /// Codex has trouble with its storage while a turn's items are read.
    var failsOnItems = false
    private(set) var connections = 0
    private(set) var requests: [String] = []
    init(limit: Int) { self.limit = limit }

    func add(thread: String, turns: [Object]) { lock.withLock { self.turns[thread] = turns } }
    func latestTurn(thread: String) -> String? { lock.withLock { turns[thread]?.last.map { string($0["id"]) } } }
    /// Resuming this thread always takes the connection down (a reply over any limit).
    func drop(thread: String) { lock.withLock { _ = dropping.insert(thread) } }
    /// Codex refuses to resume this thread (its rollout is gone).
    func refuse(thread: String) { lock.withLock { _ = refusing.insert(thread) } }
    func methods(_ prefix: String = "thread/") -> [String] { lock.withLock { requests.filter { $0.hasPrefix(prefix) } } }
    func open() -> Socket { lock.withLock { connections += 1 }; return Socket(self) }

    /// The reply to a request, `nil` to drop the connection, or an error object.
    fileprivate func answer(_ method: String, _ params: Object) -> (result: Object?, error: String?, drop: Bool) {
        lock.withLock { requests.append(method) }
        let thread = string(params["threadId"])
        let all = lock.withLock { turns[thread] } ?? []
        switch method {
        case "thread/resume":
            if lock.withLock({ dropping.contains(thread) }) { return (nil, nil, true) }
            if lock.withLock({ refusing.contains(thread) }) { return (nil, "no rollout found for thread id \(thread)", false) }
            let full = params["excludeTurns"] as? Bool != true
            return (["thread": ["id": thread, "status": ["type": "idle"], "turns": full ? all : [] as [Object]] as Object], nil, false)
        case "turn/interrupt" where closesOnInterrupt, "thread/items/list" where closesOnItems:
            return (nil, nil, true)
        case "thread/read":
            // As Codex 0.174.0 answers for a thread it can't load.
            if lock.withLock({ refusing.contains(thread) }) { return (nil, "thread not loaded: \(thread)", false) }
            return (["thread": ["id": thread, "status": ["type": "idle"], "turns": [] as [Object]] as Object], nil, false)
        case "thread/turns/list":
            let view = string(params["itemsView"]).isEmpty ? "summary" : string(params["itemsView"])
            var list = string(params["sortDirection"]) == "asc" ? all : all.reversed()
            let start = Int(string(params["cursor"])) ?? 0, end = min(list.count, start + (params["limit"] as? Int ?? 25))
            list = start < end ? Array(list[start..<end]) : []
            let data = list.map { turn -> Object in
                var copy = turn; copy["itemsView"] = view
                let items = turn["items"] as? [Object] ?? []
                switch view {
                case "full": break
                case "notLoaded": copy["items"] = [] as [Object]
                default: copy["items"] = [items.first { string($0["type"]) == "userMessage" }, items.last { string($0["type"]) == "agentMessage" }].compactMap { $0 }
                }
                return copy
            }
            return (["data": data, "nextCursor": end < all.count ? String(end) as Any : NSNull()], nil, false)
        case "thread/items/list" where failsOnItems:
            return (nil, "failed to read thread items", false)
        case "thread/items/list":
            guard let turn = all.first(where: { string($0["id"]) == string(params["turnId"]) }) else { return (nil, "unknown turn", false) }
            let defer_ = object(params["deferOutput"])["commandExecution"] as? Bool == true
            var items = turn["items"] as? [Object] ?? []
            if string(params["sortDirection"]) == "desc" { items.reverse() }
            let start = Int(string(params["cursor"])) ?? 0, end = min(items.count, start + (params["limit"] as? Int ?? 25))
            let data = (start < end ? Array(items[start..<end]) : []).map { item -> Object in
                var copy = item
                if defer_, string(item["type"]) == "commandExecution" { copy["aggregatedOutput"] = NSNull(); return ["turnId": turn["id"] ?? "", "item": copy, "outputDeferred": true] }
                return ["turnId": turn["id"] ?? "", "item": copy]
            }
            return (["data": data, "nextCursor": end < items.count ? String(end) as Any : NSNull()], nil, false)
        default:
            return ([:], nil, false)
        }
    }

    final class Socket: RPCSocket, @unchecked Sendable {
        private let server: HistoryCodex
        private let lock = NSLock()
        private var outgoing: [Data] = []
        private var waiting: CheckedContinuation<Data, Error>?
        private var failure: Error?
        fileprivate init(_ server: HistoryCodex) { self.server = server }
        func send(_ text: String) async throws {
            guard let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, let id = body["id"], let method = body["method"] as? String else { return }
            let (result, error, drop) = server.answer(method, object(body["params"]))
            if drop { fail(method == "turn/interrupt" ? Self.notConnected : Self.messageTooLong); return }
            let reply: Object = error.map { ["id": id, "error": ["code": server.failsOnItems ? -32603 : -32600, "message": $0]] } ?? ["id": id, "result": result ?? [:]]
            let data = try JSONSerialization.data(withJSONObject: reply)
            // URLSessionWebSocketTask ends the connection on a message over its maximumMessageSize.
            if data.count > server.limit { fail(Self.messageTooLong); return }
            deliver(data)
        }
        /// What URLSession reports on macOS (with the same text on Linux, whose Foundation words it differently).
        static let messageTooLong = NSError(domain: NSPOSIXErrorDomain, code: Int(EMSGSIZE), userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. Message too long"])
        static let notConnected = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN), userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. Socket is not connected"])
        func receive() async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !outgoing.isEmpty { let next = outgoing.removeFirst(); lock.unlock(); continuation.resume(returning: next); return }
                if let failure { lock.unlock(); continuation.resume(throwing: failure); return }
                waiting = continuation; lock.unlock()
            }
        }
        func close() { fail(CancellationError()) }
        private func deliver(_ data: Data) {
            lock.lock()
            guard failure == nil else { lock.unlock(); return }
            if let waiting { self.waiting = nil; lock.unlock(); waiting.resume(returning: data); return }
            outgoing.append(data); lock.unlock()
        }
        private func fail(_ error: Error) {
            lock.lock()
            guard failure == nil else { lock.unlock(); return }
            failure = error; outgoing.removeAll()
            let waiting = self.waiting; self.waiting = nil; lock.unlock()
            waiting?.resume(throwing: error)
        }
    }
}

/// #445: a worker ran a scale test for 19 hours in one turn. Its saved command output made
/// that one turn 69 MiB, over the 64 MiB WebSocket limit, so every restore of it dropped
/// the connection shared by all Codex sessions, and ymux reconnected every 3 to 4 seconds.
final class LargeThreadRestoreTests: XCTestCase {
    /// A message limit of 1 MiB stands for the real 64 MiB.
    static let limit = 1024 * 1024
    /// One turn like the worker's: its question, a commentary, `commands` command runs with
    /// 64 KiB of saved output each (Codex's cap) and the final answer.
    static func longTurn(_ id: String, commands: Int, answer: String) -> Object {
        let output = String(repeating: "x", count: 64 * 1024)
        var items: [Object] = [["type": "userMessage", "id": id + "-user", "content": [["type": "text", "text": "Run the scale test rounds."]]],
                               ["type": "agentMessage", "id": id + "-commentary", "text": "Starting round 1.", "phase": "commentary"]]
        items += (0..<commands).map { ["type": "commandExecution", "id": "\(id)-command-\($0)", "command": "round \($0)", "status": "completed", "aggregatedOutput": output] }
        items.append(["type": "agentMessage", "id": id + "-final", "text": answer, "phase": "final_answer"])
        return ["id": id, "status": "completed", "items": items]
    }
    static func shortTurn(_ id: String, answer: String) -> Object {
        ["id": id, "status": "completed", "items": [["type": "userMessage", "id": id + "-user", "content": [] as [Object]], ["type": "agentMessage", "id": id + "-answer", "text": answer]]]
    }

    /// A coordinator whose saved host is `server`: `connect()` opens a new connection to it each time.
    @MainActor private func coordinator(_ server: HistoryCodex, sessions: [(title: String, thread: String)]) throws -> (Coordinator, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-445-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A live PID (this process), which ymux never signals; the endpoint is never dialled.
        let record = HostRecord(endpoint: "ws://127.0.0.1:1/history", pid: getpid(), executable: "/unused", version: "fixture", instanceID: "fixture-host")
        try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("host.json"))
        let c = try Coordinator(directory: dir)
        c.client.openSocket = { _ in server.open() }
        let lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true)
        c.state.sessions = [lead] + sessions.enumerated().map { offset, entry in
            var s = Session(projectID: dir.path, title: entry.title, workspace: dir.path)
            s.threadID = entry.thread; s.intent = "Work"; s.lastOutcome = "completed"; s.parentID = lead.id
            s.updatedAt = Date(timeIntervalSinceNow: -Double(offset))
            // What Codex asked in these turns is known: it would read their items otherwise (CodexQuestions.swift).
            s.askedProgress = server.latestTurn(thread: entry.thread).map { AskedProgress(threadID: entry.thread, turnID: $0, complete: true) }
            return s
        }
        try c.persist()
        return (c, dir)
    }

    /// Where "Message too long" comes from: URLSession's WebSocket client fails a message
    /// over its `maximumMessageSize` with EMSGSIZE and ends the connection. ymux's limit is
    /// 64 MiB; here a 1 MiB limit and a 2 MiB reply show the same failure through ymux's client.
    @MainActor func testAReplyOverTheLimitEndsTheConnectionWithMessageTooLong() async throws {
        try skipOnLinux(.urlSessionWebSocket)
        let fixture = try WebSocketFixture(), client = RPCClient()
        client.openSocket = { URLSessionRPCSocket($0, maximumMessageSize: Self.limit) }
        defer { client.disconnect(); withExtendedLifetime(fixture) {} }
        var lost: String?
        client.onDisconnect = { lost = $0 }
        try await client.connect(endpoint: fixture.endpoint, token: "fixture")
        do { _ = try await client.call("large"); XCTFail("A 2 MiB reply passed a 1 MiB limit") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Message too long"), error.localizedDescription) }
        XCTAssertFalse(client.connected, "The whole connection ends, not just the one request")
        XCTAssertTrue(lost?.contains("Message too long") == true)
    }

    /// The worker's thread restores without asking for its turn's items, so the
    /// connection stays up and the other sessions restore too.
    @MainActor func testRestoringAThreadWithAHugeLatestTurnKeepsTheConnection() async throws {
        let server = HistoryCodex(limit: Self.limit)
        // 50 runs of 64 KiB: about 3 MiB in one turn, three times the limit.
        server.add(thread: "scale-test", turns: [Self.shortTurn("earlier", answer: "Set up."), Self.longTurn("rounds", commands: 50, answer: "All rounds done.")])
        server.add(thread: "other", turns: [Self.shortTurn("other-1", answer: "Other answer")])
        let (c, dir) = try coordinator(server, sessions: [("Scale test", "scale-test"), ("Other worker", "other")])
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        try await c.connect()
        XCTAssertTrue(c.client.connected, "Restoring dropped the connection: \(c.connectionDetail)")
        XCTAssertEqual(c.connection, "Connected")
        let worker = try XCTUnwrap(c.state.sessions.first { $0.threadID == "scale-test" })
        XCTAssertEqual(worker.activity, "Idle")
        XCTAssertEqual(worker.latestOutput, "All rounds done.", "The final answer comes from the turn's summary")
        XCTAssertEqual(c.state.sessions.first { $0.threadID == "other" }?.activity, "Idle")
        XCTAssertTrue(c.restoreFailures.isEmpty)
        XCTAssertEqual(server.connections, 1)
        XCTAssertFalse(server.methods().contains("thread/items/list"), "A turn with a final answer isn't a compaction")
    }

    /// A trailing compaction turn has no answer in its summary; its few items show it's a
    /// compaction, so the answer before it stays the session's latest.
    @MainActor func testACompactionTurnIsStillRecognizedFromItsItems() async throws {
        let server = HistoryCodex(limit: Self.limit)
        server.add(thread: "lead", turns: [Self.longTurn("work", commands: 30, answer: "Real answer"),
                                           ["id": "compact", "status": "completed", "items": [["type": "contextCompaction", "id": "c1"]]]])
        let (c, dir) = try coordinator(server, sessions: [("Long lead", "lead")])
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        try await c.connect()
        XCTAssertTrue(c.client.connected)
        XCTAssertEqual(c.state.sessions.first { $0.threadID == "lead" }?.latestOutput, "Real answer")
        // Reconnecting to a host that kept running also asks which subagents it runs (#462).
        XCTAssertEqual(server.methods().filter { $0 != "thread/loaded/list" }, ["thread/resume", "thread/turns/list", "thread/items/list"])
    }

    /// A provider change needs every item; they come a page at a time, none over the limit.
    @MainActor func testAHandoffReadsAHugeTurnInPages() async throws {
        // A page of 50 items with 64 KiB each is about 3 MiB, so this limit is 4 MiB and the turn 6 MiB.
        let server = HistoryCodex(limit: 4 * Self.limit)
        server.add(thread: "scale-test", turns: [Self.shortTurn("earlier", answer: "Set up."), Self.longTurn("rounds", commands: 100, answer: "All rounds done.")])
        let (c, dir) = try coordinator(server, sessions: [("Scale test", "scale-test")])
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/history", token: "fixture")
        let session = try XCTUnwrap(c.state.sessions.first { $0.threadID == "scale-test" })
        let result = try await c.resumeWithAllTurns(session)
        let turns = object(result["thread"])["turns"] as? [Object] ?? []
        XCTAssertEqual(turns.map { string($0["id"]) }, ["earlier", "rounds"])
        XCTAssertEqual((turns[1]["items"] as? [Object])?.count, 103, "Every item, in order")
        XCTAssertEqual(string((turns[1]["items"] as? [Object])?.last?["text"]), "All rounds done.")
        XCTAssertTrue(c.client.connected)
    }

    /// A thread whose resume always drops the connection: the first drop blames every
    /// restore in flight; next time those go after the others, one at a time, and the one
    /// that drops it again alone is set aside, by name. Reconnects back off meanwhile.
    @MainActor func testAThreadThatKeepsDroppingTheConnectionIsSetAsideAndTheRestRestore() async throws {
        let server = HistoryCodex(limit: Self.limit)
        server.drop(thread: "poison")
        for name in ["a", "b"] { server.add(thread: name, turns: [Self.shortTurn(name + "-1", answer: "Answer " + name)]) }
        let (c, dir) = try coordinator(server, sessions: [("Scale test", "poison"), ("Worker A", "a"), ("Worker B", "b")])
        defer { c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let poison = try XCTUnwrap(c.state.sessions.first { $0.threadID == "poison" }).id
        c.maintenanceEnabled = true
        // Claude isn't part of this; don't run its CLI for models when Codex is down.
        c.claudeStartedWithoutCodex = true

        let start = Date()
        await c.maintenanceTick()
        XCTAssertFalse(c.client.connected)
        XCTAssertEqual(c.restoreFailures[poison]?.count, 1)
        XCTAssertFalse(c.restoreStopped(poison), "One drop with others in flight doesn't prove anything")
        XCTAssertTrue(c.connectionDetail.hasPrefix("Retrying in 2s"), c.connectionDetail)
        XCTAssertTrue(c.connectionDetail.contains("“Scale test”"), "The status names the session: \(c.connectionDetail)")
        XCTAssertTrue(c.connectionDetail.contains("Message too long"), c.connectionDetail)
        XCTAssertGreaterThanOrEqual(c.nextReconnect.timeIntervalSince(start), 2, "Waits before the next attempt")
        XCTAssertEqual(server.connections, 1)

        // End each backoff early and let the next tick reconnect.
        for _ in 0..<5 where !c.client.connected {
            c.nextReconnect = .distantPast
            await c.maintenanceTick()
        }
        XCTAssertTrue(c.client.connected, c.connectionDetail)
        XCTAssertTrue(c.restoreStopped(poison))
        XCTAssertEqual(c.restoreFailures.count, 1, "The others were cleared once they restored")
        XCTAssertLessThanOrEqual(server.connections, 4)
        for name in ["a", "b"] { XCTAssertEqual(c.state.sessions.first { $0.threadID == name }?.activity, "Idle") }
        XCTAssertTrue(c.connectionDetail.contains("stopped restoring “Scale test”"), c.connectionDetail)
        XCTAssertEqual(c.view.restoreFailures[poison]?.stopped, true)

        // It stays aside: no more reconnects, and the periodic reconcile leaves it alone.
        let connections = server.connections, resumes = server.methods().filter { $0 == "thread/resume" }.count
        c.lastReconciliation = .distantPast
        await c.maintenanceTick()
        XCTAssertEqual(server.connections, connections)
        XCTAssertEqual(server.methods().filter { $0 == "thread/resume" }.count, resumes)
        XCTAssertTrue(c.client.connected)
        XCTAssertEqual((c.sessionInfo(c.state.sessions.first { $0.id == poison }!)["restore"] as? Object)?["stopped"] as? Bool, true)

        // Its manager can retire it although its state can't be confirmed (expected 4).
        let worker = try XCTUnwrap(c.state.sessions.first { $0.id == poison })
        XCTAssertEqual(worker.activity, "Unknown")
        try c.retireWorker(poison, expectedRevision: worker.revision)
        XCTAssertEqual(c.state.sessions.first { $0.id == poison }?.archived, true)
        XCTAssertNil(c.restoreFailures[poison])
    }

    /// A thread Codex can't resume (its rollout file was moved away) is set aside after
    /// three refusals, and the user can archive it.
    @MainActor func testAThreadCodexRefusesToResumeIsSetAsideAndCanBeArchived() async throws {
        let server = HistoryCodex(limit: Self.limit)
        server.refuse(thread: "moved")
        let (c, dir) = try coordinator(server, sessions: [("Moved rollout", "moved")])
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let id = try XCTUnwrap(c.state.sessions.first { $0.threadID == "moved" }).id
        if let i = c.state.sessions.firstIndex(where: { $0.id == id }) { c.state.sessions[i].activeTurn = "lost-turn"; c.state.sessions[i].activity = "Unknown" }
        XCTAssertFalse(c.canArchiveSettledSession(c.state.sessions.first { $0.id == id }!))
        try await c.connect()
        XCTAssertTrue(c.client.connected)
        for _ in 0..<2 { _ = try? await c.refresh(id) }
        XCTAssertTrue(c.restoreStopped(id))
        XCTAssertTrue(c.canArchiveSettledSession(c.state.sessions.first { $0.id == id }!))
        try c.archiveSettledSession(id)
        let archived = try XCTUnwrap(c.state.sessions.first { $0.id == id })
        XCTAssertTrue(archived.archived); XCTAssertNil(archived.activeTurn)
        XCTAssertTrue(archived.lastOutcome.contains("couldn't restore"), archived.lastOutcome)
    }

    /// Found in the Dev check: the periodic reconcile only read a thread whose restore had
    /// failed, so "thread not loaded" came back every 30 s and the session was never set
    /// aside. It now tries the restore again, which counts, and names the session.
    @MainActor func testTheReconcileRetriesAFailedRestoreUntilItIsSetAside() async throws {
        let server = HistoryCodex(limit: Self.limit)
        server.refuse(thread: "moved")
        server.add(thread: "ok", turns: [Self.shortTurn("ok-1", answer: "Fine")])
        let (c, dir) = try coordinator(server, sessions: [("Moved rollout", "moved"), ("Worker", "ok")])
        defer { c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let id = try XCTUnwrap(c.state.sessions.first { $0.threadID == "moved" }).id
        if let i = c.state.sessions.firstIndex(where: { $0.id == id }) { c.state.sessions[i].activeTurn = "lost-turn"; c.state.sessions[i].activity = "Unknown" }
        c.maintenanceEnabled = true
        c.claudeStartedWithoutCodex = true
        await c.maintenanceTick()
        XCTAssertTrue(c.client.connected, c.connectionDetail)
        XCTAssertEqual(c.restoreFailures[id]?.count, 1)
        for _ in 0..<2 {
            c.lastReconciliation = .distantPast
            await c.maintenanceTick()
            XCTAssertFalse(c.connectionDetail.contains("thread not loaded"), c.connectionDetail)
        }
        XCTAssertTrue(c.restoreStopped(id), "\(String(describing: c.restoreFailures[id]))")
        XCTAssertTrue(c.connectionDetail.contains("stopped restoring “Moved rollout”"), c.connectionDetail)
        // Set aside, the next reconcile leaves it alone and keeps saying why.
        let resumes = server.methods().filter { $0 == "thread/resume" }.count
        c.lastReconciliation = .distantPast
        await c.maintenanceTick()
        XCTAssertEqual(server.methods().filter { $0 == "thread/resume" }.count, resumes)
        XCTAssertTrue(c.connectionDetail.contains("stopped restoring “Moved rollout”"), c.connectionDetail)
    }

    /// The issue's contradiction: `ymux_archive_worker` said busy while inspect said Idle. An
    /// idle thread status with a turn ymux never saw end leaves the session Unknown (refresh
    /// it), not Idle beside a running turn.
    @MainActor func testAnIdleStatusForAnUnfinishedTurnLeavesTheSessionUnknown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-445-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var s = Session(projectID: dir.path, title: "Worker", workspace: dir.path)
        s.threadID = "t"; s.activeTurn = "turn-before-restart"; s.activity = "Unknown"
        c.state.sessions = [s]
        c.observe("thread/status/changed", ["threadId": "t", "status": ["type": "idle"]])
        XCTAssertEqual(c.state.sessions[0].activity, "Unknown")
        XCTAssertEqual(c.sessionInfo(c.state.sessions[0])["turnRunning"] as? Bool, true)
        c.state.sessions[0].activeTurn = nil
        c.observe("thread/status/changed", ["threadId": "t", "status": ["type": "idle"]])
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
    }

    /// Found in the Dev check: pressing Interrupt on the turn a restart drain waits for ends
    /// the drain, and Codex can exit before it replies. That's the interrupt working, not
    /// "Socket is not connected"; ymux reconnects and reconciles the turn.
    @MainActor func testAnInterruptThatEndsADrainIsNotReportedAsFailed() async throws {
        let server = HistoryCodex(limit: Self.limit)
        server.add(thread: "sleep", turns: [Self.shortTurn("sleep-1", answer: "Waiting")])
        let (c, dir) = try coordinator(server, sessions: [("Sleeping test", "sleep")])
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        try await c.connect()
        let id = try XCTUnwrap(c.state.sessions.first { $0.threadID == "sleep" }).id
        if let i = c.state.sessions.firstIndex(where: { $0.id == id }) { c.state.sessions[i].activeTurn = "long-turn"; c.state.sessions[i].activity = "Running" }
        server.closesOnInterrupt = true
        c.client.onServerDraining?()
        try await c.interrupt(id)
        XCTAssertEqual(server.methods("turn/"), ["turn/interrupt"])
    }

    /// During a restart drain the view names the turns Codex waits for, and since when.
    @MainActor func testADrainListsTheTurnsItWaitsFor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-445-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var running = Session(projectID: dir.path, title: "Sleeping test", workspace: dir.path)
        running.threadID = "t1"; running.activeTurn = "long-turn"; running.activity = "Running"
        var idle = Session(projectID: dir.path, title: "Idle", workspace: dir.path); idle.threadID = "t2"
        // A turn ymux lost track of on a thread it couldn't restore isn't loaded in Codex.
        var lost = Session(projectID: dir.path, title: "Moved rollout", workspace: dir.path)
        lost.threadID = "t3"; lost.activeTurn = "lost-turn"; lost.activity = "Unknown"
        c.state.sessions = [running, idle, lost]
        c.restoreFailures[lost.id] = RestoreFailure(count: 3, reason: "no rollout found", connectionLost: false, stopped: true)
        XCTAssertTrue(c.view.turnsBlockingDrain.isEmpty)
        c.client.onServerDraining?()
        XCTAssertEqual(c.view.turnsBlockingDrain.map(\.title), ["Sleeping test"])
        let since = try XCTUnwrap(c.view.drainingSince)
        c.client.onServerDraining?()
        XCTAssertEqual(c.view.drainingSince, since, "A second drain error doesn't restart the clock")
    }
}
