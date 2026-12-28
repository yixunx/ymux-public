import XCTest
@testable import YmuxCore

/// Exercise the lead's tools, including the provider check before reuseWorker (#509).
@MainActor final class WorkerReuseTests: XCTestCase {
    private func call(_ f: HibernationFixture, _ name: String, _ args: Object) async -> (ok: Bool, text: String) {
        let result = await f.c.executeTool(id: 1, params: [
            "threadId": f.session(f.lead).threadID, "callId": UUID().uuidString, "tool": name, "arguments": args
        ])
        return (result["success"] as? Bool == true, string((result["contentItems"] as? [Object])?.first?["text"]))
    }

    private func reuse(_ f: HibernationFixture) async -> (ok: Bool, text: String) {
        await call(f, "ymux_reuse_worker", ["session_id": f.worker, "goal_id": f.goal, "expected_revision": f.session(f.worker).revision])
    }

    private func send(_ f: HibernationFixture) async {
        let result = await call(f, "ymux_send_instruction", [
            "session_id": f.worker, "expected_revision": f.session(f.worker).revision, "instruction": "Continue"
        ])
        XCTAssertTrue(result.ok, result.text)
    }

    func testClaudeResumesArchivedConversationOnNextInstruction() async throws {
        try await checkTerminalReuse(.claude)
    }

    func testPiResumesArchivedConversationOnNextInstruction() async throws {
        try await checkTerminalReuse(.pi)
    }

    private func checkTerminalReuse(_ provider: AgentProvider) async throws {
        let f = try HibernationFixture(); defer { f.tearDown() }
        f.c.terminalPromptAckTimeout = 5
        if provider == .pi {
            let cli = f.root.appendingPathComponent("pi")
            try "#!/bin/sh\necho 1.5.2\n".write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            f.c.state.settings.piExecutable = cli.path
            f.c.state.sessions[f.index(f.worker)].modelChoice = ModelChoice(provider: .pi, model: "test/model", effort: "low")
        }
        try await f.c.send(f.worker, text: "Begin")
        await f.until("first turn") { f.session(f.worker).reportedTurnStatus == "completed" }
        let finished = f.session(f.worker)
        XCTAssertEqual(finished.reportedTurnStatus, "completed")
        XCTAssertTrue(f.c.terminalIsOpen(f.worker))
        let retirement = await call(f, "ymux_archive_worker", ["session_id": f.worker, "expected_revision": finished.revision])
        guard retirement.ok else { return XCTFail(retirement.text) }
        let archived = f.session(f.worker)
        XCTAssertTrue(archived.archived)
        XCTAssertEqual(archived.activity, "Unknown")
        XCTAssertTrue(archived.lastOutcome.hasSuffix(Coordinator.disconnectedOutcomeSuffix))
        XCTAssertFalse(f.c.terminalIsOpen(f.worker))

        let result = await reuse(f)
        guard result.ok else { return XCTFail(result.text) }
        let reused = f.session(f.worker)
        XCTAssertFalse(reused.archived)
        XCTAssertEqual(reused.activity, "Idle")
        XCTAssertFalse(reused.lastOutcome.hasSuffix(Coordinator.disconnectedOutcomeSuffix))
        XCTAssertEqual(reused.revision, archived.revision + 1)
        XCTAssertEqual(reused.reportedTurnID, finished.reportedTurnID)
        XCTAssertEqual(f.launches, [f.worker])
        XCTAssertFalse(f.c.terminalIsOpen(f.worker))

        await send(f)
        XCTAssertEqual(f.launches, [f.worker, f.worker])
        XCTAssertEqual(f.texts(f.worker), ["Begin", "Continue"])
        XCTAssertEqual(f.session(f.worker).threadID, finished.threadID)
        let arguments = try XCTUnwrap(f.c.fakeTerminals.plans[f.worker])
        let flag = try XCTUnwrap(arguments.firstIndex(of: provider == .claude ? "--resume" : "--session-id"))
        XCTAssertEqual(arguments.dropFirst(flag + 1).first, finished.threadID)
    }

    func testCodexRefreshesArchivedThreadBeforeReuse() async throws {
        let f = try HibernationFixture(); defer { f.tearDown() }
        let i = f.index(f.worker), log = f.root.appendingPathComponent("requests")
        f.c.state.sessions[i].modelChoice = nil
        f.c.state.sessions[i].archived = true
        f.c.state.sessions[i].activity = "Unknown"
        f.c.state.sessions[i].intent = "Previous work"
        let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
        defer { withExtendedLifetime(peer) {} }
        try await f.c.client.connect(endpoint: peer.endpoint, token: "test")
        let thread = f.session(f.worker).threadID
        let result = await reuse(f)
        guard result.ok else { return XCTFail(result.text) }
        XCTAssertEqual(f.session(f.worker).activity, "Idle")
        await send(f)
        let requests = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(requests.contains("thread/resume \(thread)"))
        XCTAssertTrue(requests.contains("turn/start \(thread)"))
    }

    func testRestartedWorkerWithSavedTurnCanBeReused() async throws {
        let f = try HibernationFixture(); defer { f.tearDown() }
        let i = f.index(f.worker)
        f.c.state.sessions[i].archived = true
        f.c.state.sessions[i].reportedTurnID = "ended"
        f.c.state.sessions[i].reportedTurnStatus = "failed"
        f.c.state.sessions[i].lastOutcome = "failed: original detail"
        try f.c.persist()
        try await f.restart()
        XCTAssertEqual(f.session(f.worker).activity, "Unknown")
        let result = await reuse(f)
        XCTAssertTrue(result.ok, result.text)
        XCTAssertEqual(f.session(f.worker).activity, "Idle")
        XCTAssertEqual(f.session(f.worker).lastOutcome, "failed: original detail")
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testOpenTerminalStillBlocksReuse() async throws {
        let f = try HibernationFixture(); defer { f.tearDown() }
        let i = f.index(f.worker)
        f.c.state.sessions[i].archived = true
        f.c.state.sessions[i].reportedTurnID = "done"
        f.c.state.sessions[i].reportedTurnStatus = "completed"
        f.c.terminalStarted(f.worker)
        let embedded = await reuse(f)
        XCTAssertFalse(embedded.ok)
        f.c.terminalEnded(f.worker, exit: nil)
        try String(getpid()).write(to: f.c.directory.appendingPathComponent("terminal-\(f.worker).pid"), atomically: true, encoding: .utf8)
        let external = await reuse(f)
        XCTAssertFalse(external.ok)
        XCTAssertTrue(f.session(f.worker).archived)
        XCTAssertTrue(f.launches.isEmpty)
    }

    func testUnsettledTerminalWorkerStaysArchived() async throws {
        let f = try HibernationFixture(); defer { f.tearDown() }
        let i = f.index(f.worker)
        f.c.state.sessions[i].archived = true
        let records: [(String?, String?, String?)] = [
            ("old", "completed", "new"), (nil, nil, nil), ("old", "inProgress", nil),
            (nil, "completed", nil) // Changing conversations clears the turn ID but can leave its status.
        ]
        for (turn, status, active) in records {
            f.c.state.sessions[i].reportedTurnID = turn
            f.c.state.sessions[i].reportedTurnStatus = status
            f.c.state.sessions[i].activeTurn = active
            let result = await reuse(f)
            XCTAssertFalse(result.ok)
            XCTAssertTrue(result.text.contains("ymux_start_worker"), result.text)
            XCTAssertTrue(f.session(f.worker).archived)
            XCTAssertEqual(f.session(f.worker).revision, 0)
        }
        XCTAssertTrue(f.launches.isEmpty)
    }
}
