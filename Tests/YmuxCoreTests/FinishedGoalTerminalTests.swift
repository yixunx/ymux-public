import XCTest
@testable import YmuxCore

final class FinishedGoalTerminalTests: XCTestCase {
    @MainActor private func fixture(provider: AgentProvider = .codex) throws -> (Coordinator, URL, Goal, Session, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-finished-terminals-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager"
        var goal = Goal(managerID: "", title: "Ship it")
        var lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true)
        goal.managerID = lead.id; goal.projectIDs = [dir.path]; goal.automaticOwner = true
        lead.threadID = "lead"; lead.parentID = manager.id; lead.coordinatorGoalID = goal.id; lead.activity = "Idle"; lead.modelChoice = ModelChoice(provider: provider, model: "m", effort: "low")
        var chat = Session(projectID: "meta", title: "Side chat", workspace: dir.path); chat.threadID = "chat"; chat.activity = "Idle"
        chat.sideChatGoalID = goal.id
        c.state.sessions = [manager, lead, chat]; c.state.goals = [goal]
        // Stands in for the app's terminal pool.
        c.fakeTerminals.onStop = { [weak c] id in
            guard let c else { return }
            if c.state.sessions.first(where: { $0.id == id })?.provider == .claude { c.claudeTerminalExited(id) }
            c.embeddedAttachments.remove(id)
        }
        for id in [manager.id, lead.id, chat.id] { c.embeddedAttachments.insert(id) }
        return (c, dir, goal, lead, chat)
    }

    @MainActor func testFinishingAGoalClosesItsSettledAgentsTerminalsAndLeavesOthers() throws {
        let (c, dir, goal, lead, chat) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let manager = c.state.sessions[0]
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertEqual(c.embeddedAttachments, [manager.id])
        XCTAssertTrue(c.isOnFinishedGoal(c.state.sessions[1])); XCTAssertTrue(c.isOnFinishedGoal(c.state.sessions[2]))
        XCTAssertFalse(c.isOnFinishedGoal(manager))
        XCTAssertTrue(c.state.sessions[1].archived); XCTAssertFalse(c.state.sessions[2].archived)
        XCTAssertEqual(c.state.sessions.first { $0.id == lead.id }?.activity, "Idle")
        // Reopening doesn't close anything; terminals attach again when you open the agent.
        try c.setGoalStatus(goal.id, status: "active")
        c.embeddedAttachments.formUnion([lead.id, chat.id]); c.parkSettledTerminals()
        XCTAssertEqual(c.embeddedAttachments, [manager.id, lead.id, chat.id])
    }

    @MainActor func testABusyLeadKeepsItsTerminalUntilItSettles() throws {
        let (c, dir, goal, lead, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        c.state.sessions[1].activeTurn = "turn"; c.state.sessions[1].activity = "Running"
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertTrue(c.embeddedAttachments.contains(lead.id))
        c.parkSettledTerminals()
        XCTAssertTrue(c.embeddedAttachments.contains(lead.id))
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        c.parkSettledTerminals()
        XCTAssertFalse(c.embeddedAttachments.contains(lead.id))
        XCTAssertTrue(c.state.sessions[1].archived)
        // Unarchiving and attaching again later stays attached.
        try c.archive(lead.id)
        c.embeddedAttachments.insert(lead.id); c.parkSettledTerminals()
        XCTAssertTrue(c.embeddedAttachments.contains(lead.id))
    }

    @MainActor func testReopeningBeforeTheLeadSettlesCancelsClosing() throws {
        let (c, dir, goal, lead, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        c.state.sessions[1].activeTurn = "turn"; c.state.sessions[1].activity = "Running"
        try c.setGoalStatus(goal.id, status: "done")
        try c.setGoalStatus(goal.id, status: "active")
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        c.parkSettledTerminals()
        XCTAssertTrue(c.embeddedAttachments.contains(lead.id))
        XCTAssertFalse(c.state.sessions[1].archived)
        XCTAssertFalse(c.pendingTerminalParking.contains(lead.id))
    }

    @MainActor func testAClosedClaudeLeadStaysIdleAndIsNotStartedAtLaunch() throws {
        let (c, dir, goal, lead, _) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: dir) }
        c.claudeReady.insert(lead.id)
        let outcome = c.state.sessions[1].lastOutcome
        XCTAssertFalse(c.waitsForFinishedGoal(c.state.sessions[1]))
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertFalse(c.claudeReady.contains(lead.id)); XCTAssertFalse(c.embeddedAttachments.contains(lead.id))
        XCTAssertEqual(c.state.sessions[1].activity, "Idle"); XCTAssertEqual(c.state.sessions[1].lastOutcome, outcome)
        XCTAssertTrue(c.goalOwnerHasSettled(c.state.sessions[1]))
        XCTAssertTrue(c.waitsForFinishedGoal(c.state.sessions[1]))
        // An ordinary disconnect is still reported.
        try c.setGoalStatus(goal.id, status: "active")
        XCTAssertFalse(c.waitsForFinishedGoal(c.state.sessions[1]))
        c.claudeTerminalExited(lead.id)
        XCTAssertEqual(c.state.sessions[1].activity, "Unknown")
    }

    /// A data folder with a goal manager, a done goal led by `finished` and an
    /// active goal led by `active`, whose saved host is the fixture (#210).
    @MainActor private func restartFixture(_ peer: WebSocketFixture, finished: AgentProvider, finishedActivity: String) throws -> (Coordinator, URL, Session, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-finished-restart-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let host = HostRecord(endpoint: peer.endpoint, pid: getpid(), executable: "/unused", version: "fixture", instanceID: "fixture-host")
        try JSONEncoder().encode(host).write(to: dir.appendingPathComponent("host.json"))
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"; manager.activity = "Idle"
        var done = Goal(managerID: manager.id, title: "Shipped"); done.status = "done"
        let open = Goal(managerID: manager.id, title: "Still going")
        var lead = Session(projectID: "meta", title: "Done lead", workspace: dir.path, manager: true)
        lead.threadID = "finished-thread"; lead.parentID = manager.id; lead.coordinatorGoalID = done.id; lead.activity = finishedActivity
        lead.intent = "Earlier work"; lead.reportedTurnID = "old-turn"
        lead.modelChoice = ModelChoice(provider: finished, model: "m", effort: "low")
        var other = Session(projectID: "meta", title: "Active lead", workspace: dir.path, manager: true)
        other.threadID = "active-thread"; other.parentID = manager.id; other.coordinatorGoalID = open.id; other.activity = "Unknown"; other.intent = "Current work"
        other.modelChoice = ModelChoice(provider: .codex, model: "m", effort: "low")
        c.state.sessions = [manager, lead, other]; c.state.goals = [done, open]
        try c.persist()
        return (c, dir, lead, other)
    }

    @MainActor func testRestartLeavesFinishedGoalLeadsStoppedThroughReconciliation() async throws {
        for provider in [AgentProvider.claude, .codex] {
            // The fixture closes the connection if anything reads or resumes the finished lead's thread.
            let peer = try WebSocketFixture(threadLifecycle: true, restoreOutcomes: ["finished-thread": "drop"])
            let (c, dir, lead, other) = try restartFixture(peer, finished: provider, finishedActivity: provider == .claude ? "Unknown" : "Idle")
            defer { c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: dir); withExtendedLifetime(peer) {} }
            var launched: [String] = []
            c.fakeTerminals.onLaunch = { session in launched.append(session.id); throw YmuxError.message("no terminal in tests") }
            try await c.connect()
            XCTAssertTrue(c.client.connected, "\(provider)")
            XCTAssertEqual(c.deferredThreads, provider == .codex ? [lead.id] : [])
            c.maintenanceEnabled = true
            await c.maintenanceTick()
            XCTAssertTrue(c.client.connected, "\(provider): reconciliation touched the finished lead's thread")
            XCTAssertEqual(launched, [], "\(provider): reconciliation started Claude for a finished goal's lead")
            XCTAssertEqual(c.state.sessions.first { $0.id == other.id }?.activity, "Idle", "the active goal's lead is still reconciled")
        }
    }

    @MainActor func testWorkSentToAFinishedGoalsCodexWorkerResumesItsThreadFirst() async throws {
        let peer = try WebSocketFixture(threadLifecycle: true)
        let (c, dir, lead, _) = try restartFixture(peer, finished: .codex, finishedActivity: "Idle")
        defer { c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: dir); withExtendedLifetime(peer) {} }
        // A worker on the finished goal, which the human asks for one more thing.
        c.state.sessions[1].goalID = c.state.sessions[1].coordinatorGoalID; c.state.sessions[1].coordinatorGoalID = nil; c.state.sessions[1].manager = false
        try c.persist()
        try await c.connect()
        XCTAssertEqual(c.deferredThreads, [lead.id])
        try await c.send(lead.id, text: "One more thing")
        XCTAssertEqual(c.deferredThreads, [])
        XCTAssertEqual(c.state.sessions.first { $0.id == lead.id }?.activeTurn, "fixture-turn")
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
    }

    /// #235: Codex keeps a thread and its MCP servers loaded while ymux's connection
    /// is subscribed, whether or not a terminal is attached.
    @MainActor private func requests(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    @MainActor private func waitForRequest(_ line: String, in log: URL, file: StaticString = #filePath, lineNumber: UInt = #line) async throws {
        for _ in 0..<100 {
            if requests(log).contains(line) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("No \(line) in \(requests(log))", file: file, line: lineNumber)
    }
    @MainActor private func unloadFixture() throws -> (WebSocketFixture, URL, Coordinator, URL, Goal, Session, Session) {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-unload-\(UUID().uuidString).log")
        let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
        let (c, dir, goal, lead, chat) = try fixture()
        return (peer, log, c, dir, goal, lead, chat)
    }
    @MainActor func testFinishingAGoalUnloadsItsCodexThreadsOnceTheySettle() async throws {
        let (peer, log, c, dir, goal, lead, chat) = try unloadFixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: log); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        // No terminal is needed for a thread to be loaded.
        c.embeddedAttachments.remove(chat.id)
        c.state.sessions[1].activeTurn = "turn"; c.state.sessions[1].activity = "Running"
        try c.setGoalStatus(goal.id, status: "done")
        try await waitForRequest("thread/unsubscribe chat", in: log)
        XCTAssertFalse(requests(log).contains("thread/unsubscribe lead"), "a busy lead keeps its thread")
        XCTAssertFalse(requests(log).contains("thread/unsubscribe manager"), "the goal manager isn't on the goal")
        XCTAssertEqual(c.deferredThreads, [chat.id])
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        c.parkSettledTerminals()
        try await waitForRequest("thread/unsubscribe lead", in: log)
        XCTAssertEqual(c.deferredThreads, [chat.id, lead.id])
        // Reopening resumes the same thread before the review turn.
        XCTAssertTrue(c.state.sessions[1].archived)
        try c.setGoalStatus(goal.id, status: "active")
        await c.goalWorkTasks[goal.id]?.value
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, lead.id)
        let sent = requests(log)
        XCTAssertLessThan(sent.firstIndex(of: "thread/unsubscribe lead")!, sent.firstIndex(of: "thread/resume lead")!)
        XCTAssertLessThan(sent.firstIndex(of: "thread/resume lead")!, sent.firstIndex(of: "turn/start lead")!)
        XCTAssertEqual(c.deferredThreads, [chat.id])
        XCTAssertEqual(sent.filter { $0 == "thread/unsubscribe lead" }.count, 1)
    }
    @MainActor func testATerminalResumingWaitsForAnUnsubscribeOnItsWay() async throws {
        let (peer, log, c, dir, goal, _, chat) = try unloadFixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: log); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.sessions[1].activeTurn = "turn"; c.state.sessions[1].activity = "Running"
        try c.setGoalStatus(goal.id, status: "done")
        // The Attach button right after the goal is finished, before the unsubscribe has gone out.
        _ = try await c.terminalRequest(chat.id, method: "thread/resume", params: ["threadId": "chat"])
        let sent = requests(log)
        XCTAssertLessThan(sent.firstIndex(of: "thread/unsubscribe chat")!, sent.firstIndex(of: "thread/resume chat")!)
        XCTAssertFalse(c.deferredThreads.contains(chat.id))
    }
    @MainActor func testArchivingAnAgentUnloadsItsThreadAndReusingItResumesFirst() async throws {
        let (peer, log, c, dir, goal, lead, _) = try unloadFixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: log); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var worker = Session(projectID: "meta", title: "Worker", workspace: dir.path); worker.threadID = "worker"; worker.activity = "Idle"; worker.parentID = lead.id; worker.goalID = goal.id
        c.state.sessions.append(worker)
        try c.retireWorker(worker.id, expectedRevision: worker.revision)
        try await waitForRequest("thread/unsubscribe worker", in: log)
        XCTAssertEqual(c.deferredThreads, [worker.id])
        c.state.sessions[3].archived = false
        try await c.send(worker.id, text: "Back to work")
        let sent = requests(log)
        XCTAssertLessThan(sent.firstIndex(of: "thread/resume worker")!, sent.firstIndex(of: "turn/start worker")!)
    }
    @MainActor func testAReconnectTreatsArchivedAgentsLikeFinishedOnes() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-unload-\(UUID().uuidString).log")
        let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
        let (c, dir, lead, _) = try restartFixture(peer, finished: .codex, finishedActivity: "Idle")
        defer { c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: log); withExtendedLifetime(peer) {} }
        var retired = Session(projectID: "meta", title: "Retired", workspace: dir.path); retired.threadID = "retired"; retired.activity = "Idle"; retired.archived = true
        c.state.sessions.append(retired); try c.persist()
        try await c.connect()
        XCTAssertEqual(c.deferredThreads, [lead.id, retired.id])
        XCTAssertFalse(requests(log).contains("thread/resume retired"))
        XCTAssertFalse(requests(log).contains { $0.hasPrefix("thread/unsubscribe") }, "a new connection isn't subscribed to anything it skipped")
    }
    @MainActor func testClearingAConversationUnloadsTheOldThread() async throws {
        let (peer, log, c, dir, _, lead, _) = try unloadFixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: log); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.connection = "Connected"
        _ = try await c.terminalRequest(lead.id, method: "thread/start", params: [:])
        XCTAssertEqual(c.state.sessions[1].threadID, "replacement-thread")
        try await waitForRequest("thread/unsubscribe lead", in: log)
        XCTAssertFalse(requests(log).contains("thread/unsubscribe replacement-thread"))
        XCTAssertFalse(c.deferredThreads.contains(lead.id), "the session's current thread is loaded")
    }
    @MainActor func testQuittingKeepsAFinishedGoalsClaudeLeadIdle() throws {
        let (c, dir, goal, lead, _) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: dir) }
        try c.setGoalStatus(goal.id, status: "done")
        // Started on demand after the goal was done, then closed by ymux at quit.
        c.claudeReady.insert(lead.id); c.embeddedAttachments.insert(lead.id)
        c.claudeTerminalExited(lead.id)
        XCTAssertEqual(c.state.sessions[1].activity, "Idle")
        XCTAssertFalse(c.claudeReady.contains(lead.id))
        // A process that exits by itself is still reported.
        c.claudeReady.insert(lead.id)
        c.claudeTerminalExited(lead.id, exited: (1, "crash"))
        XCTAssertEqual(c.state.sessions[1].activity, "Unknown")
    }
    /// #232: Overview hides the agents of finished goals and subgoals unless asked,
    /// and shows them again when the goal is reopened.
    @MainActor func testOverviewHidesAgentsOfFinishedGoalsByDefault() throws {
        let (c, dir, open, lead, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let manager = c.state.sessions[0]
        c.state.sessions[2].standalone = true
        var worker = Session(projectID: "meta", title: "Worker", workspace: dir.path); worker.parentID = lead.id; worker.goalID = open.id
        var archived = Session(projectID: "meta", title: "Old worker", workspace: dir.path); archived.parentID = lead.id; archived.goalID = open.id; archived.archived = true
        var finished = Goal(managerID: "", title: "Shipped")
        var sub = Goal(managerID: manager.id, title: "Shipped part"); sub.parentGoalID = finished.id
        var snoozed = Goal(managerID: manager.id, title: "Later"); snoozed.status = "snoozed"
        func leadOf(_ goal: Goal) -> Session {
            var s = Session(projectID: "meta", title: goal.title + " lead", workspace: dir.path, manager: true)
            s.parentID = manager.id; s.coordinatorGoalID = goal.id; s.activity = "Idle"; return s
        }
        // A busy worker outlives its goal's completion (idle ones are retired).
        var busy = Session(projectID: "meta", title: "Shipped worker", workspace: dir.path)
        busy.parentID = c.state.sessions[1].id; busy.goalID = finished.id; busy.activity = "Running"; busy.activeTurn = "turn"
        var finishedLead = leadOf(finished)
        finishedLead.workspace = finishedLead.projectID
        finished.managerID = finishedLead.id; finished.projectIDs = [finishedLead.projectID]
        c.state.sessions += [worker, archived, finishedLead, leadOf(sub), leadOf(snoozed), busy]
        c.state.goals = [open, finished, sub, snoozed]
        try c.setGoalStatus(sub.id, status: "done"); try c.setGoalStatus(finished.id, status: "done")
        let titles = { (archived: Bool, finished: Bool) in Set(c.overviewSessions(includeArchived: archived, includeFinished: finished).map(\.title)) }
        // Side chats never show on Overview.
        XCTAssertEqual(titles(false, false), ["Goal manager", "Lead", "Worker", "Later lead"])
        XCTAssertEqual(titles(true, false), ["Goal manager", "Lead", "Worker", "Old worker", "Later lead"])
        XCTAssertEqual(titles(false, true), ["Goal manager", "Lead", "Worker", "Later lead", "Shipped worker"])
        XCTAssertEqual(titles(true, true), ["Goal manager", "Lead", "Worker", "Old worker", "Later lead", "Shipped lead", "Shipped part lead", "Shipped worker"])
        // Reopening the goal brings back its agents; its finished subgoal stays hidden.
        try c.setGoalStatus(finished.id, status: "active")
        XCTAssertEqual(titles(false, false), ["Goal manager", "Lead", "Worker", "Later lead", "Shipped lead", "Shipped worker"])
    }
}
