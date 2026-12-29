import XCTest
@testable import YmuxCore

final class ClaudeCheckpointTests: XCTestCase {
    @MainActor private func fixture(_ directory: URL) throws -> (Coordinator, Session) {
        let c = try Coordinator(directory: directory)
        var s = Session(projectID: "/p", title: "Claude", workspace: "/p")
        s.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        s.threadID = "thread"; c.state.sessions = [s]
        c.claudePlugins[s.id] = directory.appendingPathComponent("binding")
        return (c, s)
    }
    @MainActor private func request(_ c: Coordinator, _ s: Session, _ op: String, _ fields: Object = [:]) async throws -> Object {
        var body = fields; body["binding"] = "binding"; body["threadId"] = s.threadID
        return try await c.claudeRequest(s.id, operation: op, body: body)
    }
    @MainActor func testClearRetainsClaudeSessionGoalAndRoleAcrossReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var sessionID = "", goalID = ""
        do {
            let (c, original) = try fixture(dir)
            var owner = original; owner.manager = true; owner.parentID = "parent"
            var goal = Goal(managerID: owner.id, title: "Retain the task")
            goal.workState = "human"; goal.humanActions = ["Review the result"]
            owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 2
            goal.coordinatorGeneration = 2; goal.automaticOwner = true
            sessionID = owner.id; goalID = goal.id
            goal.projectIDs = [c.state.sessions.first?.projectID ?? dir.path]; c.initializeLedger(&goal)
            c.state.sessions = [owner]; c.state.goals = [goal]
            try c.ensureGoalLedger(goal.id)
            c.state.goals?[0].ledgerEntries?.append(GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Durable task decision"))
            let ledger = c.goalLedger(goal.id)
            _ = try await request(c, owner, "ready")
            _ = try await request(c, owner, "event", ["kind": "ended", "reason": "clear"])
            XCTAssertTrue(c.claudeReady.contains(owner.id))
            let response = try await c.claudeRequest(owner.id, operation: "prompt", body: ["binding": "binding", "threadId": "after-clear", "text": "Continue the assigned goal"])
            let changed = c.state.sessions[0]
            XCTAssertEqual(changed.id, owner.id); XCTAssertEqual(changed.threadID, "after-clear")
            XCTAssertEqual(changed.previousThreadIDs, [owner.threadID])
            XCTAssertEqual(changed.coordinatorGoalID, goal.id); XCTAssertEqual(changed.parentID, "parent")
            XCTAssertEqual(changed.coordinatorGeneration, 2); XCTAssertTrue(changed.manager)
            XCTAssertEqual(c.goalLedger(goal.id), ledger)
            XCTAssertEqual(c.state.goals?[0].humanActions, ["Review the result"])
            XCTAssertNil(response["context"], "Stable role instructions travel via --append-system-prompt-file, not per-turn prompt context")
            XCTAssertTrue(c.claudeContext(changed).contains(goal.id))
            XCTAssertTrue(c.claudeContext(changed).contains("You are the lead of goal"))
        }
        let restored = try Coordinator(directory: dir)
        let owner = try XCTUnwrap(restored.state.sessions.first { $0.id == sessionID })
        XCTAssertEqual(owner.threadID, "after-clear"); XCTAssertEqual(owner.coordinatorGoalID, goalID)
        XCTAssertEqual(owner.parentID, "parent"); XCTAssertTrue(owner.manager)
        XCTAssertTrue(jsonText(try restored.goalLedgerPage(goalID, managerID: sessionID)).contains("Durable task decision"))
    }

    @MainActor func testSystemPromptDigestSurvivesReconnectAndCompactionUntilItChanges() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var sessionID = ""
        do {
            let (c, s) = try fixture(dir)
            c.state.settings.claudeExecutable = "/usr/bin/true"
            sessionID = s.id
            _ = try c.claudeArguments(s)
            _ = try await request(c, s, "ready")
            XCTAssertEqual(c.state.sessions[0].claudeHeldContext, HeldContext(threadID: s.threadID, digest: Coordinator.contextDigest(c.claudeContext(s))))
            try c.persist()
        }
        let restored = try Coordinator(directory: dir)
        restored.state.settings.claudeExecutable = "/usr/bin/true"
        restored.claudePlugins[sessionID] = dir.appendingPathComponent("binding")
        var s = try XCTUnwrap(restored.state.sessions.first { $0.id == sessionID })
        _ = try restored.claudeArguments(s)
        _ = try await request(restored, s, "ready")
        XCTAssertFalse(restored.claudeNeedsSystemPromptRefresh(restored.state.sessions[0]))
        // Changing context triggers an idle refresh; compaction does not invalidate stable system prompt.
        restored.state.sessions[0].handoffContext = "Handoff"; s = restored.state.sessions[0]
        XCTAssertTrue(restored.claudeNeedsSystemPromptRefresh(s))
        _ = try restored.claudeArguments(s)
        _ = try await request(restored, s, "ready")
        XCTAssertFalse(restored.claudeNeedsSystemPromptRefresh(restored.state.sessions[0]))
        _ = try await request(restored, s, "context", ["text": NSNull()])
        XCTAssertFalse(restored.claudeNeedsSystemPromptRefresh(restored.state.sessions[0]), "System prompt survives compaction")
    }

    @MainActor func testAppPromptAfterClearCompletesInTheNewConversation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, s) = try fixture(dir)
        _ = try await request(c, s, "ready")
        _ = try await request(c, s, "event", ["kind": "ended", "reason": "clear"])
        // ymux's own prompt runs before anything is typed, so only its events name the new conversation.
        func event(_ fields: Object) async throws { var body = fields; body["binding"] = "binding"; _ = try await c.claudeRequest(s.id, operation: "event", body: body) }
        try await event(["kind": "started", "threadId": "after-clear", "turnId": "t1"])
        XCTAssertEqual(c.state.sessions[0].threadID, "after-clear")
        XCTAssertEqual(c.state.sessions[0].previousThreadIDs, ["thread"])
        try await event(["kind": "completed", "threadId": "after-clear", "turnId": "t1", "answer": "Done", "reason": "answer"])
        XCTAssertEqual(c.state.sessions[0].reportedTurnID, "t1")
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "completed")
        // A late event from the conversation it left never switches back.
        try await event(["kind": "completed", "threadId": "thread", "turnId": "old", "answer": "Late", "reason": "answer"])
        XCTAssertEqual(c.state.sessions[0].threadID, "after-clear")
        XCTAssertEqual(c.state.sessions[0].reportedTurnID, "t1")
        // The checkpoint taken after that turn belongs to the new conversation.
        var body: Object = ["binding": "binding", "threadId": "after-clear"]
        let upload = try await c.claudeRequest(s.id, operation: "checkpoint-start", body: body)
        XCTAssertFalse(string(upload["uploadId"]).isEmpty)
        body["threadId"] = "thread"
        do { _ = try await c.claudeRequest(s.id, operation: "checkpoint-start", body: body); XCTFail("Old conversation checkpoint accepted") } catch {}
    }

    @MainActor func testClaudeReconnectKeepsBindingAndRejectsStalePlugin() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, session) = try fixture(dir)
        _ = try await request(c, session, "ready")
        c.claudeTerminalExited(session.id)
        XCTAssertEqual(c.state.sessions[0].id, session.id)
        XCTAssertEqual(c.state.sessions[0].threadID, session.threadID)
        c.claudePlugins[session.id] = dir.appendingPathComponent("replacement-binding")
        do { _ = try await request(c, session, "ready"); XCTFail("Stale plugin accepted") } catch {}
        _ = try await c.claudeRequest(session.id, operation: "ready", body: ["binding": "replacement-binding", "threadId": session.threadID])
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        XCTAssertEqual(c.state.sessions[0].threadID, session.threadID)
        XCTAssertTrue(c.claudeReady.contains(session.id))
    }

    @MainActor func testLargeCheckpointIsCompleteAtomicAndPrivate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, s) = try fixture(dir)
        let path = dir.appendingPathComponent("claude/\(s.id)/transcript.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = Data("old valid checkpoint".utf8); try old.write(to: path)
        let text = jsonText(["threadId": s.threadID, "messages": [["role": "assistant", "text": String(repeating: "中文😀", count: 500_000)]]])
        XCTAssertGreaterThan(text.utf8.count, 4_194_304)
        let upload = string(try await request(c, s, "checkpoint-start")["uploadId"])
        var start = text.startIndex, index = 0
        while start < text.endIndex {
            let end = text.index(start, offsetBy: 20_000, limitedBy: text.endIndex) ?? text.endIndex
            _ = try await request(c, s, "checkpoint-chunk", ["uploadId": upload, "index": index, "text": String(text[start..<end])])
            XCTAssertEqual(try Data(contentsOf: path), old)
            start = end; index += 1
        }
        _ = try await request(c, s, "checkpoint-finish", ["uploadId": upload, "count": index])
        XCTAssertEqual(try Data(contentsOf: path), Data(text.utf8))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertNil(c.claudeCheckpoints[s.id])
    }
    @MainActor func testInvalidOrStaleCheckpointNeverReplacesGoodFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, s) = try fixture(dir)
        let path = dir.appendingPathComponent("claude/\(s.id)/transcript.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("preserved".utf8).write(to: path)
        let upload = string(try await request(c, s, "checkpoint-start")["uploadId"])
        for fields: Object in [["uploadId": upload, "index": 1, "text": "{}"], ["uploadId": "stale", "index": 0, "text": "{}"], ["uploadId": upload, "index": 0, "text": String(repeating: "x", count: 524289)]] {
            do { _ = try await request(c, s, "checkpoint-chunk", fields); XCTFail("Invalid chunk accepted") } catch {}
        }
        _ = try await request(c, s, "checkpoint-chunk", ["uploadId": upload, "index": 0, "text": "{\"threadId\":\"foreign\",\"messages\":[]}"])
        do { _ = try await request(c, s, "checkpoint-finish", ["uploadId": upload, "count": 2]); XCTFail("Incomplete checkpoint accepted") } catch {}
        do { _ = try await request(c, s, "checkpoint-finish", ["uploadId": upload, "count": 1]); XCTFail("Foreign checkpoint accepted") } catch {}
        XCTAssertEqual(try String(contentsOf: path), "preserved")
        XCTAssertNil(c.claudeCheckpoints[s.id])
    }
    @MainActor func testCompletionIsIdempotentAndCannotClearNewerTurn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, s) = try fixture(dir)
        var manager = Session(projectID: "/p", title: "Manager", workspace: "/p"); manager.manager = true
        c.state.sessions.append(manager); c.state.sessions[0].parentID = manager.id
        c.state.sessions[0].activeTurn = "first"; c.state.sessions[0].activity = "Running"
        let completed: Object = ["kind": "completed", "turnId": "first", "answer": "done", "reason": "completed"]
        _ = try await request(c, s, "event", completed)
        let updates = c.state.supervisorUpdates?.map(\.id)
        _ = try await request(c, s, "event", completed)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.id), updates)
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        c.state.sessions[0].activeTurn = "second"; c.state.sessions[0].activity = "Running"
        _ = try await request(c, s, "event", completed)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "second")
        XCTAssertEqual(c.state.sessions[0].activity, "Running")
    }
    @MainActor func testCompletedClaudeResumesNativeHistoryWithoutCheckpoint() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, original) = try fixture(dir)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        var s = original; s.reportedTurnID = "completed-turn"
        _ = try c.claudeTerminalCommand(s)
        let script = try String(contentsOf: dir.appendingPathComponent("embedded-\(s.id).command"))
        XCTAssertTrue(script.contains("'--resume' 'thread'"))
        _ = try c.claudeTerminalCommand(original)
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("embedded-\(s.id).command")).contains("'--session-id' 'thread'"))
    }
    @MainActor func testClaudeTranscriptStartedWithoutPromptIsNotReusedAsNewSession() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, s) = try fixture(dir)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudeProjectsDirectory = dir.appendingPathComponent("claude-home/projects")
        let folder = c.claudeProjectsDirectory.appendingPathComponent("-p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let native = folder.appendingPathComponent("thread.jsonl")
        let script = { try String(contentsOf: dir.appendingPathComponent("embedded-\(s.id).command")) }
        // Startup metadata only: Claude would refuse `--session-id thread` as already in use.
        try "{\"type\":\"mode\",\"sessionId\":\"thread\"}\n{\"type\":\"system\",\"subtype\":\"informational\"}\n".write(to: native, atomically: true, encoding: .utf8)
        _ = try c.claudeTerminalCommand(s)
        let replaced = c.state.sessions[0].threadID
        XCTAssertNotEqual(replaced, "thread")
        XCTAssertTrue(try script().contains("'--session-id' '\(replaced)'"))
        // A transcript with a message resumes, even without a ymux checkpoint.
        c.state.sessions[0].threadID = "thread"
        try "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}\n".write(to: native, atomically: true, encoding: .utf8)
        _ = try c.claudeTerminalCommand(c.state.sessions[0])
        XCTAssertEqual(c.state.sessions[0].threadID, "thread")
        XCTAssertTrue(try script().contains("'--resume' 'thread'"))
    }
}
