import XCTest
@testable import YmuxCore

/// A Codex app-server in the test process with threads that spawn subagents, answering as
/// codex-cli 0.175.0 does (measured with a private host, #462): interrupting a turn leaves
/// the subagents it started running; `turn/interrupt` names the turn it means; a restart
/// drain refuses `thread/resume` but still reads threads, lists turns and interrupts, and the
/// host is gone once the last turn ends.
final class SubagentCodex: @unchecked Sendable {
    struct Thread { var parent: String?; var path: String?; var turn: String; var status: String; var updatedAt: Double = 1_800_000_000; var loaded = true; var answer: String? }
    private let lock = NSLock()
    private var threads: [String: Thread] = [:]
    private var sockets: [Socket] = []
    private var log: [(method: String, thread: String)] = []
    private var isDraining = false, refused: Set<String> = [], deaf: Set<String> = [], quiet = false
    private var spawnsOnInterrupt: [String: (id: String, thread: Thread)] = [:]

    func add(_ id: String, parent: String? = nil, path: String? = nil, status: String = "inProgress", updatedAt: Double = 1_800_000_000, loaded: Bool = true, answer: String? = nil) {
        lock.withLock { threads[id] = Thread(parent: parent, path: path, turn: id + "-turn", status: status, updatedAt: updatedAt, loaded: loaded, answer: answer) }
    }
    /// A subagent that is being spawned as `thread` is interrupted, and whose turn starts after it.
    func spawn(_ id: String, parent: String, path: String, whenInterrupting thread: String) {
        lock.withLock { spawnsOnInterrupt[thread] = (id, Thread(parent: parent, path: path, turn: id + "-turn", status: "inProgress")) }
    }
    func startDraining() { lock.withLock { isDraining = true } }
    /// The next app-server: it has loaded nothing yet.
    func restart() { lock.withLock { isDraining = false; for id in threads.keys { threads[id]?.loaded = false } } }
    func refuse(_ method: String) { lock.withLock { _ = refused.insert(method) } }
    /// Never answers an interrupt of this thread.
    func ignoreInterrupts(of thread: String) { lock.withLock { _ = deaf.insert(thread) } }
    /// Sends no notifications: ymux quit before they arrived.
    func loseNotifications() { lock.withLock { quiet = true } }
    var running: Set<String> { lock.withLock { Set(threads.filter { $0.value.status == "inProgress" }.keys) } }
    func requests(_ method: String) -> [String] { lock.withLock { log.filter { $0.method == method }.map(\.thread) } }
    func open() -> Socket { let s = Socket(self); lock.withLock { sockets.append(s) }; return s }
    func notify(_ method: String, _ params: Object) {
        let open = lock.withLock { quiet ? [] : sockets }
        for s in open { s.deliver(["method": method, "params": params]) }
    }
    private func object(_ id: String, _ t: Thread) -> Object {
        var value: Object = ["id": id, "cwd": "/work/" + id, "status": ["type": !t.loaded ? "notLoaded" : t.status == "inProgress" ? "active" : "idle"], "updatedAt": t.updatedAt, "turns": [] as [Object], "parentThreadId": t.parent ?? NSNull(), "source": "appServer"]
        if let parent = t.parent { value["source"] = ["subAgent": ["thread_spawn": ["parent_thread_id": parent, "agent_path": t.path ?? NSNull(), "depth": 1] as Object]] }
        return value
    }
    /// nil: no answer.
    fileprivate func answer(_ method: String, _ p: Object) -> Result<Object, Refusal>? {
        let id = string(p["threadId"])
        lock.lock(); defer { lock.unlock() }
        log.append((method, id))
        if refused.contains(method) { return .failure(Refusal("unknown method \(method)")) }
        switch method {
        case "thread/loaded/list":
            return .success(["data": threads.filter(\.value.loaded).keys.sorted(), "nextCursor": NSNull()])
        case "thread/resume":
            if isDraining { return .failure(Refusal("Server is draining; retry after reconnecting")) }
            guard threads[id] != nil else { return .failure(Refusal("no rollout found for thread id \(id)")) }
            threads[id]?.loaded = true
            return .success(["thread": object(id, threads[id]!)])
        case "thread/read":
            guard let t = threads[id] else { return .failure(Refusal("thread not loaded: \(id)")) }
            return .success(["thread": object(id, t)])
        case "thread/turns/list":
            guard let t = threads[id] else { return .failure(Refusal("thread not loaded: \(id)")) }
            return .success(["data": [["id": t.turn, "status": t.status, "startedAt": t.updatedAt - 60, "itemsView": "summary",
                                       "items": t.answer.map { [["type": "agentMessage", "id": "a", "text": $0]] } ?? [] as [Object]] as Object], "nextCursor": NSNull()])
        case "turn/interrupt":
            if deaf.contains(id) { return nil }
            guard let t = threads[id], t.status == "inProgress" else { return .failure(Refusal("no active turn to interrupt")) }
            guard t.turn == string(p["turnId"]) else { return .failure(Refusal("expected active turn id \(string(p["turnId"])) but found \(t.turn)")) }
            threads[id]?.status = "interrupted"
            let late = spawnsOnInterrupt.removeValue(forKey: id), gone = isDraining && !threads.contains { $0.value.status == "inProgress" }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [self] in
                notify("thread/status/changed", ["threadId": id, "status": ["type": "idle"]])
                notify("turn/completed", ["threadId": id, "turn": ["id": t.turn, "status": "interrupted", "items": [] as [Object]] as Object])
                if let late { lock.withLock { threads[late.id] = late.thread } }
                if gone { let all = lock.withLock { sockets }; for s in all { s.close() } }
            }
            return .success([:])
        default: return .success([:])
        }
    }
    struct Refusal: Error { let message: String; init(_ message: String) { self.message = message } }

    final class Socket: RPCSocket, @unchecked Sendable {
        private let server: SubagentCodex, lock = NSLock()
        private var outgoing: [Data] = [], waiting: CheckedContinuation<Data, Error>?, closed = false
        fileprivate init(_ server: SubagentCodex) { self.server = server }
        func send(_ text: String) async throws {
            guard let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, let id = body["id"], let method = body["method"] as? String else { return }
            switch server.answer(method, YmuxCore.object(body["params"])) {
            case nil: break
            case .success(let result): deliver(["id": id, "result": result])
            case .failure(let refusal): deliver(["id": id, "error": ["code": -32600, "message": refusal.message] as Object])
            }
        }
        func receive() async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !outgoing.isEmpty { let next = outgoing.removeFirst(); lock.unlock(); continuation.resume(returning: next); return }
                if closed { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                waiting = continuation; lock.unlock()
            }
        }
        func deliver(_ message: Object) {
            guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
            lock.lock()
            guard !closed else { lock.unlock(); return }
            if let waiting { self.waiting = nil; lock.unlock(); waiting.resume(returning: data); return }
            outgoing.append(data); lock.unlock()
        }
        func close() {
            lock.lock(); closed = true; let waiting = self.waiting; self.waiting = nil; lock.unlock()
            waiting?.resume(throwing: CancellationError())
        }
    }
}

/// #462: ymux quit and interrupted a Codex worker whose native subagent kept running. The old
/// host waited for it for 25 minutes, ymux showed the worker as the turn in the way, its
/// Interrupt did nothing and the lead never heard that the worker had stopped.
@MainActor final class CodexSubagentTests: XCTestCase {
    struct World { let c: Coordinator; let server: SubagentCodex; let host: Process; let lead: String; let worker: String; let other: String }
    private var cleanup: [() -> Void] = []
    override func tearDown() async throws { cleanup.forEach { $0() }; cleanup = [] }

    /// A lead, a worker whose turn started /root/ci_follow, which started /root/ci_follow/deep, and
    /// another worker, idle, with its own running subagent. Another client runs a turn with one too.
    private func world(workerTurn: String = "inProgress", savedTurn: String? = "worker-turn", leadProvider: AgentProvider = .codex, connect: Bool = true) async throws -> World {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-462-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Stands for the host's process, which exits when its drain ends.
        let host = Process(); host.executableURL = URL(fileURLWithPath: "/bin/sleep"); host.arguments = ["300"]; try host.run()
        try JSONEncoder().encode(HostRecord(endpoint: "ws://127.0.0.1:1/subagents", pid: host.processIdentifier, executable: "/unused", version: "fixture", instanceID: "old-host")).write(to: dir.appendingPathComponent("host.json"))
        let server = SubagentCodex()
        server.add("worker", status: workerTurn, answer: nil)
        server.add("ci", parent: "worker", path: "/root/ci_follow", updatedAt: 1_800_000_100)
        server.add("deep", parent: "ci", path: "/root/ci_follow/deep", updatedAt: 1_800_000_050)
        server.add("other", status: "completed", answer: "Docs updated")
        server.add("links", parent: "other", path: "/root/link_check")
        server.add("foreign"); server.add("foreign-sub", parent: "foreign", path: "/root/ci_follow")
        let c = try Coordinator(directory: dir)
        c.client.openSocket = { _ in server.open() }
        var lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true); lead.modelChoice = ModelChoice(provider: leadProvider, model: leadProvider == .claude ? "claude-haiku-5-5" : "gpt", effort: "low")
        var worker = Session(projectID: dir.path, title: "Worker", workspace: dir.path); worker.threadID = "worker"; worker.parentID = lead.id
        worker.intent = "Fix it"; worker.activeTurn = savedTurn; worker.activity = connect ? "Running" : "Unknown"
        var other = Session(projectID: dir.path, title: "Docs worker", workspace: dir.path); other.threadID = "other"; other.parentID = lead.id
        other.intent = "Docs"; other.lastOutcome = "completed"; other.reportedTurnID = "other-turn"; other.activity = "Idle"
        c.state.sessions = [lead, worker, other]
        // No model catalogs from the CLIs on this machine.
        c.state.settings.claudeExecutable = "/nonexistent/claude"; c.state.settings.piExecutable = "/nonexistent/pi"
        try c.persist()
        if connect { try await c.client.connect(endpoint: "ws://127.0.0.1:1/subagents", token: "fixture") }
        cleanup.append { c.stopMaintenance(); c.client.disconnect(); if host.isRunning { host.terminate() }; try? FileManager.default.removeItem(at: dir) }
        return World(c: c, server: server, host: host, lead: lead.id, worker: worker.id, other: other.id)
    }
    private func reports(_ w: World) -> [String] { (w.c.state.supervisorUpdates ?? []).filter { $0.sourceID == w.worker }.map(\.kind) }
    private func tool(_ name: String, _ args: Object, _ w: World) async -> String {
        if let i = w.c.state.sessions.firstIndex(where: { $0.id == w.lead }) { w.c.state.sessions[i].threadID = "lead-thread" }
        let answer = await w.c.executeTool(id: 1, params: ["threadId": "lead-thread", "callId": UUID().uuidString, "tool": name, "arguments": args])
        return string((answer["contentItems"] as? [Object])?.first?["text"])
    }
    static let unrelated: Set<String> = ["links", "foreign", "foreign-sub"]

    /// 1: the turn, the subagent it started and the one that started; nobody else's.
    func testInterruptStopsTheTurnsSubagentsAtEveryDepthAndNothingElse() async throws {
        let w = try await world()
        try await w.c.interrupt(w.worker)
        XCTAssertEqual(w.server.running, Self.unrelated)
        XCTAssertTrue(Self.unrelated.isDisjoint(with: w.server.requests("turn/interrupt")))
        XCTAssertEqual(w.server.requests("turn/interrupt").first, "worker", "the parent first, so it starts no more")
    }
    func testASubagentStartedWhileInterruptingIsStoppedToo() async throws {
        let w = try await world()
        w.server.spawn("late", parent: "ci", path: "/root/ci_follow/late", whenInterrupting: "ci")
        try await w.c.interrupt(w.worker)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(w.server.running, Self.unrelated)
        XCTAssertTrue(w.server.requests("turn/interrupt").contains("late"))
    }
    /// A parent that finished and was unloaded still links its subagent to the agent.
    func testASubagentBelowAnUnloadedOneIsStillTheAgents() async throws {
        let w = try await world()
        w.server.add("ci", parent: "worker", path: "/root/ci_follow", status: "completed", loaded: false)
        try await w.c.interrupt(w.worker)
        XCTAssertEqual(w.server.running, Self.unrelated)
    }
    /// An older Codex that can't list its threads: the turn is interrupted as before.
    func testACodexThatCannotListThreadsStillInterruptsTheTurn() async throws {
        let w = try await world()
        w.server.refuse("thread/loaded/list")
        try await w.c.interrupt(w.worker)
        XCTAssertEqual(w.server.requests("turn/interrupt"), ["worker"])
    }
    /// 3: the worker's own turn ended long ago; its subagents are what's left to stop.
    func testInterruptWorkerStopsTheSubagentsOfAnEndedTurnAndSaysSo() async throws {
        let w = try await world(workerTurn: "completed", savedTurn: nil)
        let answer = await tool("ymux_interrupt_worker", ["session_id": w.worker], w)
        XCTAssertEqual(w.server.running, Self.unrelated)
        XCTAssertTrue(answer.contains("ci_follow"), answer); XCTAssertTrue(answer.contains("already ended"), answer)
        let again = await tool("ymux_interrupt_worker", ["session_id": w.worker], w)
        XCTAssertFalse(again.contains("interruption requested"), "Nothing ran: \(again)")
        XCTAssertTrue(again.contains("nothing to interrupt"), again)
    }

    /// 1 and 4: quitting stops them all, idle agents' subagents too, and takes the turn's end
    /// Codex sends at once, so nothing is left unknown for the next start.
    func testQuitStopsEverySubagentAndRecordsHowTheTurnEnded() async throws {
        let w = try await world()
        try await w.c.interruptForQuit(skippingDisconnectedCodex: true)
        try w.c.recordQuit()
        XCTAssertEqual(w.server.running, ["foreign", "foreign-sub"])
        let worker = try XCTUnwrap(w.c.state.sessions.first { $0.id == w.worker })
        XCTAssertNil(worker.activeTurn); XCTAssertEqual(worker.lastOutcome, "interrupted")
        XCTAssertEqual(reports(w), ["Turn interrupted"])
    }
    /// A subagent that doesn't stop can't hold up the quit or make it fail.
    func testQuitKeepsItsLimitWhenASubagentDoesNotStop() async throws {
        let w = try await world()
        w.server.ignoreInterrupts(of: "ci")
        let began = Date()
        try await w.c.interruptForQuit(timeout: 1, skippingDisconnectedCodex: true)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.6)
        XCTAssertTrue(w.server.requests("turn/interrupt").contains("ci"), "It was asked to stop")
        XCTAssertFalse(w.server.running.contains("deep"), "The others stopped")
    }
    /// ymuxd's stop does the same, also when only a subagent is at work.
    func testServerShutdownStopsSubagents() async throws {
        let w = try await world(workerTurn: "completed", savedTurn: nil)
        await w.c.shutdownForServer(interruptTimeout: 2, hostGrace: 0.1, stopTerminals: {}, log: { _ in })
        XCTAssertEqual(w.server.running, ["foreign", "foreign-sub"])
    }

    /// 4: the issue itself. The last ymux interrupted the worker's turn and quit before Codex's
    /// `turn/completed` arrived; its subagent holds the old host open, and this ymux connects to it.
    func testTheNextYmuxSettlesTheEndedTurnWhileTheOldHostDrains() async throws {
        let w = try await world(workerTurn: "interrupted", connect: false)
        w.server.loseNotifications(); w.server.startDraining()
        w.c.maintenanceEnabled = true
        try await w.c.connect(); await w.c.maintenanceTick()
        XCTAssertTrue(w.c.hostDraining)
        let worker = try XCTUnwrap(w.c.state.sessions.first { $0.id == w.worker })
        XCTAssertNil(worker.activeTurn); XCTAssertEqual(worker.lastOutcome, "interrupted"); XCTAssertEqual(worker.activity, "Idle")
        XCTAssertEqual(w.c.sessionInfo(worker)["turnRunning"] as? Bool, false)
        XCTAssertEqual(reports(w), ["Turn interrupted"])
        XCTAssertEqual(w.server.running.subtracting(Self.unrelated), ["ci", "deep"], "Reading the drain stops nothing")

        // The old host exits and a new one restores the thread: the same turn isn't reported again.
        w.c.state.supervisorUpdates = []
        w.host.terminate(); w.host.waitUntilExit(); w.server.restart()
        await w.c.maintenanceTick()
        XCTAssertFalse(w.c.hostDraining); XCTAssertEqual(w.c.connection, "Connected")
        XCTAssertTrue(w.server.requests("thread/resume").contains("worker"))
        XCTAssertEqual(reports(w), [])
        XCTAssertEqual(w.c.state.sessions.first { $0.id == w.worker }?.lastOutcome, "interrupted")
    }
    /// A Claude lead needs no Codex: one waiting for news hears of it during the drain.
    func testAWaitingClaudeLeadHearsDuringTheDrain() async throws {
        let w = try await world(workerTurn: "interrupted", leadProvider: .claude, connect: false)
        w.server.loseNotifications(); w.server.startDraining()
        let wait = Task { await w.c.waitForInbox(w.lead, sources: [], timeout: 20) }
        await Task.yield()
        w.c.maintenanceEnabled = true
        try await w.c.connect(); await w.c.maintenanceTick()
        XCTAssertFalse(w.c.waitingSessionIDs.contains(w.lead), "The wait ended with the worker's report")
        w.c.finishInboxWait(w.lead, reason: "test over"); _ = await wait.value
    }
    /// Without proof of how the turn ended, it stays unknown.
    func testATurnCodexCannotAccountForStaysUnknown() async throws {
        for (status, saved, refused) in [("interrupted", "some-other-turn", nil), ("interrupted", "worker-turn", "thread/turns/list"), ("inProgress", "worker-turn", nil)] as [(String, String, String?)] {
            let w = try await world(workerTurn: status, savedTurn: saved, connect: false)
            if let refused { w.server.refuse(refused) }
            w.server.loseNotifications(); w.server.startDraining()
            w.c.maintenanceEnabled = true
            try await w.c.connect(); await w.c.maintenanceTick()
            XCTAssertTrue(w.c.hostDraining)
            let worker = try XCTUnwrap(w.c.state.sessions.first { $0.id == w.worker })
            XCTAssertEqual(worker.activeTurn, saved); XCTAssertEqual(worker.activity, "Unknown"); XCTAssertEqual(reports(w), [])
        }
    }

    // MARK: What the drain waits for

    private func drainingWorld(workerTurn: String = "interrupted") async throws -> World {
        let w = try await world(workerTurn: workerTurn, connect: false)
        w.server.loseNotifications(); w.server.startDraining()
        w.c.maintenanceEnabled = true
        try await w.c.connect(); await w.c.maintenanceTick()
        XCTAssertTrue(w.c.hostDraining)
        return w
    }
    /// 2: after reconnecting to the old host, its subagents and the other client's turns are in
    /// the way, with their owner, path and last activity; the worker whose turn ended isn't.
    func testTheDrainListsWhatCodexReallyWaitsFor() async throws {
        let w = try await drainingWorld()
        XCTAssertTrue(w.c.view.drainTurnsKnown)
        let turns = w.c.view.turnsBlockingDrain
        let rows = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0) })
        XCTAssertEqual(Set(rows.keys), ["ci", "deep", "links", "foreign", "foreign-sub"])
        XCTAssertEqual(rows["ci"]?.session?.id, w.worker); XCTAssertEqual(rows["ci"]?.title, "Worker")
        XCTAssertEqual(rows["ci"]?.turn.subagent, "/root/ci_follow"); XCTAssertEqual(rows["ci"]?.turn.lastActivity, Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertEqual(rows["deep"]?.session?.id, w.worker); XCTAssertEqual(rows["deep"]?.turn.subagent, "/root/ci_follow/deep")
        XCTAssertEqual(rows["links"]?.session?.id, w.other)
        XCTAssertNil(rows["foreign"]?.session); XCTAssertEqual(rows["foreign"]?.title, "Another Codex client"); XCTAssertEqual(rows["foreign"]?.turn.workspace, "/work/foreign")
        XCTAssertNil(rows["foreign-sub"]?.session)
        XCTAssertEqual(Set(turns.suffix(2).map(\.id)), ["foreign", "foreign-sub"], "Others' turns come last")
    }
    /// An agent's own running turn is listed as before, without a subagent's path.
    func testTheDrainListsAnAgentsOwnRunningTurn() async throws {
        let w = try await drainingWorld(workerTurn: "inProgress")
        let own = try XCTUnwrap(w.c.view.turnsBlockingDrain.first { $0.id == "worker" })
        XCTAssertEqual(own.session?.id, w.worker); XCTAssertNil(own.turn.subagent); XCTAssertEqual(own.turn.turnID, "worker-turn")
    }
    /// An older Codex can't list its threads: the agents ymux last saw running, as before.
    func testWithoutCodexsListTheDrainShowsTheAgentsLastSeenRunning() async throws {
        let w = try await world(connect: false)
        w.server.refuse("thread/loaded/list"); w.server.startDraining()
        w.c.maintenanceEnabled = true
        try await w.c.connect(); await w.c.maintenanceTick()
        XCTAssertFalse(w.c.view.drainTurnsKnown)
        XCTAssertEqual(w.c.view.turnsBlockingDrain.map(\.session?.id), [w.worker])
    }
    /// 3: a row's Interrupt stops that turn and what it started, and refuses another client's.
    func testInterruptingARowStopsThatTurnOnly() async throws {
        let w = try await drainingWorld()
        try await w.c.interruptBlockingTurn("deep")
        XCTAssertEqual(w.server.requests("turn/interrupt"), ["deep"])
        XCTAssertFalse(w.c.view.turnsBlockingDrain.contains { $0.id == "deep" })
        do { try await w.c.interruptBlockingTurn("foreign-sub"); XCTFail("Another client's") } catch { XCTAssertTrue(error.localizedDescription.contains("another Codex client"), error.localizedDescription) }
        do { try await w.c.interruptBlockingTurn("foreign"); XCTFail("Another client's") } catch { XCTAssertTrue(error.localizedDescription.contains("another Codex client"), error.localizedDescription) }
        try await w.c.interruptBlockingTurn("ci")
        XCTAssertEqual(w.server.running, Self.unrelated)
    }
    /// 3: the tool says which subagents it couldn't stop.
    func testInterruptWorkerNamesASubagentThatKeepsRunning() async throws {
        let w = try await world(workerTurn: "completed", savedTurn: nil)
        w.server.refuse("turn/interrupt")
        let answer = await tool("ymux_interrupt_worker", ["session_id": w.worker], w)
        XCTAssertTrue(answer.contains("subagents_still_running"), answer); XCTAssertTrue(answer.contains("ci_follow"), answer)
        XCTAssertFalse(answer.contains("subagents_interrupted") || answer.contains("nothing to interrupt"), answer)
    }

    // MARK: Before quitting

    /// A finished turn's subagent works on, and nothing stops it; but the quit would, so it asks.
    func testTheQuitQuestionCountsAnAgentWhoseSubagentStillRuns() async throws {
        let w = try await world(workerTurn: "completed", savedTurn: nil)
        XCTAssertTrue(w.c.sessionsWorkingForQuit.isEmpty)
        for id in ["ci", "deep", "foreign", "foreign-sub"] { w.server.notify("thread/status/changed", ["threadId": id, "status": ["type": "active"]]) }
        for _ in 0..<100 where w.c.sessionsWorkingForQuit.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(w.c.sessionsWorkingForQuit.map(\.id), [w.worker])
        let question = try XCTUnwrap(w.c.quitPlan.question)
        XCTAssertEqual(question.title, "1 session on this Mac is still working")
        XCTAssertTrue(question.text.contains("a subagent it started is still running"), question.text)
        XCTAssertTrue(w.server.requests("turn/interrupt").isEmpty, "Only a confirmed quit stops it")
        for id in ["ci", "deep"] { w.server.notify("thread/status/changed", ["threadId": id, "status": ["type": "idle"]]) }
        for _ in 0..<100 where !w.c.sessionsWorkingForQuit.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(w.c.quitPlan.question)
    }
}
