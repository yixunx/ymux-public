import XCTest
@testable import YmuxCore

@MainActor final class AgentHibernationTests: XCTestCase {
    private func fixture(_ provider: AgentProvider, panel: Bool = false) throws -> HibernationFixture {
        let f = try HibernationFixture()
        let c = f.c, i = f.index(f.worker)
        c.state.sessions[i].modelChoice = ModelChoice(provider: provider, model: provider == .pi ? "vendor/model" : "m", effort: "low")
        c.state.sessions[i].threadID = provider == .pi ? UUID().uuidString : "worker-thread"
        c.state.sessions[i].headless = panel ? true : nil
        c.state.sessions[i].reportedTurnID = "previous"
        c.state.sessions[i].reportedTurnStatus = "completed"
        c.state.sessions[i].lastOutcome = "completed"
        c.state.sessions[i].activity = "Idle"
        c.state.goals?[0].checks[0].nextCheck = Date().addingTimeInterval(20 * 86400)
        f.age([f.worker])
        if provider == .pi {
            let file = f.root.appendingPathComponent("history.jsonl")
            let rows: [Object] = [
                ["type": "session", "id": f.session(f.worker).threadID, "cwd": f.project],
                ["type": "message", "id": "a", "message": ["role": "user", "content": "Question"]],
                ["type": "message", "id": "b", "parentId": "a", "message": ["role": "assistant", "content": "Last reply"]]
            ]
            try (rows.map { jsonText($0) }.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
            c.state.sessions[i].piSessionFile = file.path
            let executable = f.root.appendingPathComponent("pi")
            try "#!/bin/sh\necho 1.12.0\n".write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            c.state.settings.piExecutable = executable.path
            f.quiesce = ["idle": true, "runningTools": 0, "dialogs": 0, "currentTurn": NSNull(), "pendingTurn": NSNull(),
                         "draft": false, "compacting": false, "queued": false, "leaf": "b", "holdUntil": Date().addingTimeInterval(60).timeIntervalSince1970 * 1000]
        }
        try c.persist()
        return f
    }

    func testPiQuiesceAndConcurrentWrites() async throws {
        let f = try fixture(.pi); defer { f.tearDown() }
        let id = f.worker, c = f.c
        try await c.ensureTerminalCLI(id)
        f.age([id])
        let clear = f.quiesce
        for (key, value) in ["idle": false, "runningTools": 1, "dialogs": 1, "currentTurn": "active", "pendingTurn": "next",
                             "compacting": true, "draft": true, "queued": true, "leaf": "not-yet-saved", "holdUntil": 1.0] as Object {
            f.quiesce = clear; f.quiesce[key] = value
            do { try await c.hibernateNow(id); XCTFail(key) } catch {}
            XCTAssertFalse(f.session(id).isHibernated, key)
        }
        XCTAssertEqual(f.released.count, 10)
        f.quiesce = clear
        let path = try XCTUnwrap(f.session(id).piSessionFile)
        f.onQuiesce = { _ in try? "changed".write(toFile: path, atomically: true, encoding: .utf8) }
        do { try await c.hibernateNow(id); XCTFail("file changed") } catch {}
        XCTAssertEqual(f.released.count, 11)
        try FileManager.default.removeItem(atPath: path)
        do { try await c.hibernateNow(id); XCTFail("no history") } catch {}
        XCTAssertTrue(f.hangUps.isEmpty)
    }

    func testPiRejectsAnUnansweredLastExchangeAndForeignHistory() throws {
        let f = try fixture(.pi); defer { f.tearDown() }
        let session = f.session(f.worker), file = try XCTUnwrap(session.piSessionFile)
        XCTAssertEqual(PiNativeSession.savedLeaf(session)?.1, "b")
        let text = try String(contentsOfFile: file, encoding: .utf8)
        let question: Object = ["type": "message", "id": "c", "parentId": "b", "message": ["role": "user"]]
        try (text + jsonText(question) + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        XCTAssertNil(PiNativeSession.savedLeaf(session))
        try text.replacingOccurrences(of: session.threadID, with: UUID().uuidString).write(toFile: file, atomically: true, encoding: .utf8)
        XCTAssertNil(PiNativeSession.resumeFile(session))
    }

    func testPiTerminalStaysAsleepUntilWorkAndReopensExactHistory() async throws {
        let f = try fixture(.pi); defer { f.tearDown() }
        let id = f.worker, previous = f.session(id)
        try await f.c.ensureTerminalCLI(id)
        f.age([id])
        await f.hibernate(id)
        XCTAssertEqual(f.hangUps, [id]); XCTAssertFalse(f.connected.contains(id))
        try await f.restart()
        XCTAssertTrue(f.session(id).isHibernated)
        XCTAssertFalse(f.c.shouldRestoreAutomatically(f.session(id)))
        try await f.c.refresh(id)
        XCTAssertTrue(f.connected.isEmpty)
        let answer = try await f.c.deliverMessage(from: f.lead, to: id, text: "Read the queue")
        XCTAssertTrue(f.texts(id).first?.contains("Read the queue") == true, "\(answer)")
        XCTAssertEqual(f.texts(id).count, 1)
        XCTAssertEqual(f.session(id).threadID, previous.threadID)
        XCTAssertFalse(f.session(id).isHibernated)
        XCTAssertFalse(f.c.claudeAwaitingHeartbeat.contains(id))
        XCTAssertEqual(Array((f.c.fakeTerminals.plans[id] ?? []).dropFirst().prefix(2)), ["--session", previous.piSessionFile!])
    }

    func testPiDoesNotCreateAnEmptyReplacementOnWake() async throws {
        let f = try fixture(.pi); defer { f.tearDown() }
        let id = f.worker
        try await f.c.ensureTerminalCLI(id)
        f.age([id]); await f.hibernate(id)
        try FileManager.default.removeItem(atPath: XCTUnwrap(f.session(id).piSessionFile))
        do { try await f.c.send(id, text: "Missing"); XCTFail() } catch {}
        XCTAssertTrue(f.session(id).isHibernated)
        XCTAssertTrue(f.texts(id).isEmpty)
        XCTAssertEqual(f.launches, [id])
    }

    /// Run the actual generated extension and HeadlessPi pipes against a small offline
    /// Pi API stand-in. Neither credentials nor an installed Pi provider are needed.
    func testHeadlessPiQuiesceAndResumeThroughTheExtension() async throws {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/node" }
        guard let node = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw XCTSkip("Node is unavailable") }
        let f = try fixture(.pi, panel: true); defer { f.c.terminals?.stopAll(); f.tearDown() }
        let id = f.worker, file = try XCTUnwrap(f.session(id).piSessionFile)
        let exe = try XCTUnwrap(f.c.state.settings.piExecutable)
        let script = #"""
        #!NODE
        if (process.argv.includes('--version')) { console.log('1.12.0'); process.exit(); }
        const fs = require('fs'), args = process.argv, arg = key => args[args.indexOf(key)+1];
        if (arg('--mode') !== 'rpc') process.exit(1);
        const source = fs.readFileSync(arg('-e'), 'utf8');
        const file = args.includes('--session') ? arg('--session') : process.env.HISTORY;
        const rows = fs.readFileSync(file, 'utf8').trim().split('\n').map(x => JSON.parse(x));
        const events = {}, pi = {registerTool(){}, registerCommand(){}, getActiveTools:()=>[], setActiveTools(){},
          getThinkingLevel:()=>'low', on:(name, f)=>events[name]=f, appendEntry(){},
          sendUserMessage:text=>fs.appendFileSync(file+'.sent', text+'\n')};
        const ctx = {mode:'rpc', isIdle:()=>true, hasPendingMessages:()=>false, sessionManager:{
          getEntries:()=>rows, getSessionFile:()=>file, getSessionId:()=>rows[0].id, getLeafId:()=>rows.at(-1).id }};
        process.stdin.resume(); process.stdin.on('end', ()=>process.exit());
        (async()=>{
          const ext = await import('data:text/javascript;base64,'+Buffer.from(source).toString('base64'));
          ext.default(pi);
          await events.session_start({}, ctx);
          if (args.includes('--session-id')) {
            console.log('{"type":"compaction_start"}');
            setTimeout(()=>console.log('{"type":"compaction_end","aborted":true}'), 800);
          }
        })();
        """#.replacingOccurrences(of: "NODE", with: node)
        try script.write(toFile: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe)
        f.c.terminalEnvironment?["HISTORY"] = file
        f.c.terminalConnectTimeout = 5
        try await f.c.ensureTerminalCLI(id)
        f.age([id])
        await f.until("compaction start") { f.c.hibernationBlockers(id).contains { $0.kind == .notIdle } }
        await f.until("compaction end") { f.c.hibernationBlockers(id).isEmpty }
        let hold = try await f.c.claudeCommand(id, operation: "quiesce", fields: ["milliseconds": 5000])
        XCTAssertNil(HibernationPolicy.piBlocker(hold, leaf: "b"))
        for operation in ["prompt", "verbatim"] {
            do { _ = try await f.c.claudeCommand(id, operation: operation, fields: ["text": "Must not run"]); XCTFail(operation) }
            catch { XCTAssertTrue(error is NothingDelivered) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file + ".sent"))
        try await f.c.releaseClaudeQuiesce(id)
        await f.hibernate(id)
        XCTAssertFalse(f.c.terminals?.isRunning(id) == true)
        try await f.restart()
        await f.c.loadSessionFeed(id)
        XCTAssertFalse(f.c.terminals?.isRunning(id) == true)
        f.c.terminalConnectTimeout = 5
        try await f.c.wake(id)
        XCTAssertTrue(f.c.claudeReady.contains(id)); XCTAssertFalse(f.session(id).isHibernated)
        XCTAssertEqual(f.session(id).piSessionFile, file)
        try await f.c.send(id, text: "Next")
        XCTAssertTrue(try String(contentsOfFile: file + ".sent", encoding: .utf8).contains("Next"))
        XCTAssertTrue(try String(contentsOfFile: file, encoding: .utf8).contains("Last reply"))
    }

    func testCodexFailedWakeLeavesMailPendingAndTheSameThreadDeferred() async throws {
        let f = try fixture(.codex); defer { f.tearDown() }
        let id = f.worker
        let peer = try WebSocketFixture(threadLifecycle: true, restoreOutcomes: ["worker-thread": "error"])
        defer { withExtendedLifetime(peer) {} }
        try await f.c.client.connect(endpoint: peer.endpoint, token: "fixture")
        f.c.hibernationTick()
        await f.until("automatic Codex hibernation") { f.session(id).isHibernated }
        let result = try await f.c.deliverMessage(from: f.lead, to: id, text: "Keep this")
        XCTAssertEqual(result["status"] as? String, "queued")
        XCTAssertEqual(f.c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        XCTAssertTrue(f.c.state.receipts.isEmpty)
        XCTAssertTrue(f.session(id).isHibernated)
        XCTAssertTrue(f.c.deferredThreads.contains(id))
        XCTAssertEqual(f.session(id).threadID, "worker-thread")
    }

    func testGoalReplyWakesCodexAndDeliversReviewOnce() async throws {
        let f = try fixture(.codex); defer { f.tearDown() }
        let id = f.lead, log = f.root.appendingPathComponent("requests")
        let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
        defer { withExtendedLifetime(peer) {} }
        let i = f.index(id)
        f.c.state.sessions[i].modelChoice = f.session(f.worker).modelChoice
        f.c.state.sessions[i].reportedTurnID = "prior"
        f.c.state.sessions[i].reportedTurnStatus = "completed"
        f.c.state.sessions[i].activity = "Idle"
        f.c.state.goals?[0].workState = "human"; f.c.state.goals?[0].humanActions = ["Review"]
        f.c.state.goals?[0].checks = []; f.c.state.goals?[0].reviewState = "none"
        try await f.c.client.connect(endpoint: peer.endpoint, token: "fixture")
        f.age([id]); await f.hibernate(id)
        f.c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft(text: "R"))
        await f.until("wake ahead of reply") { !f.session(id).isHibernated }
        XCTAssertTrue(f.c.state.receipts.isEmpty)
        try f.c.postGoalLedgerReply(f.goal, text: "Reviewed")
        await f.ticking("review sent") { f.session(id).activeTurn == "fixture-turn" }
        let messages = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(messages.filter { $0 == "turn/start lead-thread" }.count, 1)
    }

    func testScanSamplesVisibleAgentsOnceAndPropagatesQuestions() throws {
        let f = try fixture(.codex); defer { f.tearDown() }
        var parent = Goal(managerID: f.manager, title: "Parent")
        parent.background = true
        f.c.state.goals?[0].parentGoalID = parent.id
        f.c.state.goals?.append(parent)
        f.c.attention = [Attention(id: "input", wireID: "input", method: "pi/requestInput", params: [:], sessionID: f.worker, generation: 0)]
        var samples = 0
        f.c.viewedTerminals = { samples += 1; return [f.worker] }
        f.c.hibernationTick()
        XCTAssertEqual(samples, 1)
        let scan = f.c.hibernationScan(viewed: [f.worker])
        XCTAssertEqual(scan.goals[parent.id]?.asking, true)
        XCTAssertEqual(scan.goals[f.goal]?.background, true)
        for session in f.c.state.sessions {
            let now = Date()
            XCTAssertEqual(f.c.hibernationFacts(session, now: now), f.c.hibernationFacts(session, now: now, scan: scan))
        }
    }

    func testCodexBlocksWhileUnsafe() async throws {
        let f = try fixture(.codex); defer { f.tearDown() }
        let c = f.c, id = f.worker, i = f.index(id)
        func blocked(_ kind: HibernationBlocker.Kind) -> Bool { c.hibernationBlockers(id, manual: true).map(\.kind).contains(kind) }
        XCTAssertTrue(blocked(.notConnected))
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        XCTAssertEqual(c.hibernationBlockers(id), [])
        c.runningSubagents["child"] = id; XCTAssertTrue(blocked(.ownWork)); c.runningSubagents = [:]
        c.state.sessions[i].activeTurn = "busy"; XCTAssertTrue(blocked(.notIdle)); c.state.sessions[i].activeTurn = nil
        c.attention = [Attention(id: "a", wireID: "a", method: "item/commandExecution/requestApproval", params: [:], sessionID: id, generation: 0)]
        XCTAssertTrue(blocked(.question)); c.attention = []
        c.state.sessions[i].terminalPID = 123; XCTAssertTrue(blocked(.externalTerminal)); c.state.sessions[i].terminalPID = nil
        c.executingTools[id] = 1; XCTAssertTrue(blocked(.tools)); c.executingTools[id] = nil
        c.restoresInFlight.insert(id); XCTAssertTrue(blocked(.restoring)); c.restoresInFlight.remove(id)
        f.age([id], 5); XCTAssertTrue(blocked(.recentlyActive))
        f.age([id], 11); XCTAssertFalse(blocked(.recentlyActive))
        XCTAssertTrue(c.hibernationBlockers(id).map(\.kind).contains(.recentlyActive))
        _ = try c.sendMessage(from: f.lead, to: id, text: "Not delivered")
        XCTAssertTrue(blocked(.undelivered))
    }

    func testCodexUnsubscribesBeforeResumingAndSendingInBothModes() async throws {
        for panel in [false, true] {
            let f = try fixture(.codex, panel: panel); defer { f.tearDown() }
            let id = f.worker, log = f.root.appendingPathComponent("requests")
            let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
            defer { withExtendedLifetime(peer) {} }
            try await f.c.client.connect(endpoint: peer.endpoint, token: "fixture")
            if !panel { f.c.terminalStarted(id) }
            f.age([id], 11)
            try await f.c.hibernateNow(id)
            XCTAssertEqual(f.stops, panel ? [] : [id])
            XCTAssertFalse(f.c.embeddedAttachments.contains(id))
            XCTAssertTrue(f.session(id).isHibernated); XCTAssertTrue(f.c.deferredThreads.contains(id))
            XCTAssertEqual(f.session(id).activity, "Idle")
            let original = f.c.unloadingThreads[id]
            let delay = Task { await original?.value; try? await Task.sleep(nanoseconds: 120_000_000) }
            f.c.unloadingThreads[id] = delay
            let reply = Task { try await f.c.send(id, text: "Continue") }
            await f.until("wake queued") { f.c.wakingSessionIDs.contains(id) }
            XCTAssertTrue(f.session(id).isHibernated)
            XCTAssertTrue(f.c.state.receipts.isEmpty)
            try await reply.value
            XCTAssertFalse(f.session(id).isHibernated); XCTAssertFalse(f.c.deferredThreads.contains(id))
            XCTAssertEqual(f.session(id).activeTurn, "fixture-turn")
            let methods = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.hasSuffix(" worker-thread") }
            XCTAssertEqual(methods.filter { $0.hasPrefix("thread/unsubscribe") || $0.hasPrefix("thread/resume") || $0.hasPrefix("turn/start") },
                           ["thread/unsubscribe worker-thread", "thread/resume worker-thread", "turn/start worker-thread"])
        }
    }

    func testCodexLaunchRefreshAndDisconnectLeaveThreadDeferredUntilResume() async throws {
        let f = try fixture(.codex, panel: true); defer { f.tearDown() }
        let id = f.worker, log = f.root.appendingPathComponent("requests")
        let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
        defer { withExtendedLifetime(peer) {} }
        let record = HostRecord(endpoint: peer.endpoint, pid: getpid(), executable: "/unused", version: "fixture", instanceID: "fixture")
        try JSONEncoder().encode(record).write(to: f.c.directory.appendingPathComponent("host.json"))
        f.c.state.sessions[f.index(id)].hibernatedAt = Date()
        for other in [f.manager, f.lead] { f.c.state.sessions[f.index(other)].threadID = "" }
        try f.c.persist()
        try await f.restart()
        XCTAssertTrue(f.c.deferredThreads.contains(id))
        try await f.c.connect()
        try await f.c.refresh(id)
        await f.c.loadSessionFeed(id)
        XCTAssertNil(f.c.sessionFeeds[id])
        XCTAssertTrue(f.c.deferredThreads.contains(id))
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("thread/resume worker-thread"))
        try await f.c.wake(id)
        XCTAssertFalse(f.session(id).isHibernated)
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("thread/resume worker-thread"))
        f.age([id]); await f.hibernate(id)
        f.c.client.onDisconnect?("fixture")
        XCTAssertEqual(f.session(id).activity, "Idle")
        XCTAssertTrue(f.session(id).isHibernated)
    }
}
