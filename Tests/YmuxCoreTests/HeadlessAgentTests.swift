import XCTest
import YmuxProtocol
@testable import YmuxCore

/// Provider history can be older or newer than the first events a panel sees.
@MainActor final class HeadlessAgentTests: XCTestCase {
    private var root: URL!, c: Coordinator!
    private var session: Session { c.state.sessions[0] }
    private var items: [AgentFeedItem] { c.liveOutput.feed(for: session.id) }
    private var transcript: URL {
        c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(session.workspace))
            .appendingPathComponent(session.threadID + ".jsonl")
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-feed-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.terminals = FakeTerminals()
        c.claudeProjectsDirectory = root.appendingPathComponent("history")
        var s = Session(projectID: root.path, title: "Worker", workspace: root.path)
        s.headless = true
        s.threadID = UUID().uuidString.lowercased()
        s.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
        c.state.sessions = [s]
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        c.terminals?.stopAll()
        c.claudeTransport?.stop()
        c.client.disconnect()
        try? FileManager.default.removeItem(at: root)
    }

    func testClaudeLargeHistoryPreservesPromptToolsCallsAndSnapshot() async throws {
        let url = transcript
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        func line(_ value: String) throws { try file.write(contentsOf: Data((value + "\n").utf8)) }
        func blob(_ count: Int) throws {
            try line(#"{"type":"api-request-blob","payload":{"type":"user","data":"\#(String(repeating: "x", count: count))"}}"#)
        }
        try line(#"{"message":{"content":[{"type":"text","text":"first prompt"}]},"type" : "user","uuid":"first"}"#)
        try line(#"{"type":"system","subtype":"compact_boundary","uuid":"boundary"}"#)
        try line(#"{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","prompt":"also this","source_uuid":"steer"}}"#)
        try line(#"{"type":"assistant","message":{"id":"start","stop_reason":"tool_use","usage":{"input_tokens":30,"output_tokens":7},"content":[{"type":"thinking","thinking":"plan"}]}}"#)
        let tools = (1...22).map { "tool-\($0)" }
        for tool in tools {
            try line(#"{"type":"assistant","message":{"id":"start","content":[{"type":"tool_use","id":"\#(tool)","name":"Read","input":{"file_path":"sample"}}]}}"#)
        }
        try blob(2_000_000)
        try blob(1_500_000)
        try line(#"{"type":"user","uuid":"big-result","message":{"content":[{"type":"tool_result","tool_use_id":"tool-22","content":"\#(String(repeating: "y", count: 2_700_000))"}]}}"#)
        XCTAssertEqual(SessionFeed.lastClaudeRow(url), "big-result")
        try line(#"{"type":"assistant","uuid":"last","message":{"id":"end","stop_reason":"end_turn","usage":{"input_tokens":90,"output_tokens":2},"content":[{"type":"tool_use","id":"late","name":"Bash"},{"type":"text","text":"done"}]}}"#)
        try line(#"{"type":"assistant","uuid":"branch","isSidechain":true}"#)
        try blob(2_750_000)
        try file.write(contentsOf: Data(#"{"type":"user","uuid":"partial""#.utf8))
        let bytes = try file.offset()
        try file.close()
        XCTAssertGreaterThan(bytes, 8_900_000)

        await c.loadSessionFeed(session.id)
        XCTAssertEqual(SessionFeed.lastClaudeRow(url), "last")
        XCTAssertEqual(items.prefix(4).map(\.id), ["first", "boundary", "steer", "start#0"])
        XCTAssertEqual(items.first?.text, "first prompt")
        XCTAssertEqual(items.filter { $0.kind == .tool }.map(\.id), tools + ["late"])
        XCTAssertEqual(items.first { $0.id == "tool-22" }?.outputBytes, 2_700_000)
        XCTAssertEqual(items.last?.text, "done")
        let log = c.ledger(session.id)
        XCTAssertEqual(log.calls.map(\.id), ["start", "end"])
        XCTAssertEqual(log.calls.last?.toolIDs, ["tool-22"])
        XCTAssertEqual(log.calls.last?.delta, 53)
        let target = root.appendingPathComponent("snapshot.json")
        try Data("old".utf8).write(to: target)
        try HeadlessClaude.writeTranscript(url, threadID: session.threadID, to: target)
        let export = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? Object)
        XCTAssertEqual(export["threadId"] as? String, session.threadID)
        let messages = try XCTUnwrap(export["messages"] as? [Object])
        XCTAssertEqual(messages.first?["text"] as? String, "first prompt")
        XCTAssertEqual(messages.compactMap { ($0["toolUses"] as? [Object])?.first?["tool_use_id"] as? String }, tools + ["late"])
        let output = messages.compactMap { ($0["toolResults"] as? [Object])?.first?["text"] as? String }
        XCTAssertEqual(output.first?.count, 2_700_000)
    }

    func testClaudeLongHistoryBoundsVisibleItemsAndLedgerIndependently() async throws {
        try Data().write(to: transcript)
        let file = try FileHandle(forWritingTo: transcript)
        let blob = Data((#"{"type":"api-request-blob","data":"\#(String(repeating: "b", count: 2_500_000))"}"# + "\n").utf8)
        for i in 0..<450 {
            if i % 10 == 0 { try file.write(contentsOf: blob) }
            let row = #"{"type":"assistant","uuid":"row-\#(i)","message":{"id":"m\#(i)","content":[{"type":"text","text":"line \#(i)"}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":1}}}"#
            try file.write(contentsOf: Data((row + "\n").utf8))
        }
        XCTAssertGreaterThan(try file.offset(), 100_000_000)
        try file.close()
        await c.openSessionFeed(session)
        XCTAssertEqual(items.count, SessionFeed.itemLimit)
        XCTAssertEqual(items.first?.text, "line 50")
        XCTAssertEqual(items.last?.text, "line 449")
        let log = c.ledger(session.id)
        XCTAssertEqual(log.earlier, 250)
        XCTAssertEqual(log.calls.count, CallLedger.limit)
        XCTAssertEqual(log.calls.first?.id, "m250")
        XCTAssertEqual(log.calls.last?.id, "m449")
    }

    func testOnlyRelevantTopLevelRowsSurviveTheFilter() throws {
        let other = ["api-request-blob", "api-request-shape", "queue-operation", "progress", "file-history-snapshot"]
        let rows = other.map { #"{"payload":[{"type":"user","text":"\"type\":\"system\""}],"type":"\#($0)"}"# }
        let input = rows + ["malformed", #"{"type":"attachment"}"#, #"{"type":"system"}"#, #"{"type":"assistant"}"#, #"{"type":"user"}"#]
        try input.joined(separator: "\r\n").write(to: transcript, atomically: true, encoding: .utf8)
        var reader = try TranscriptRows(transcript, claude: true)
        var seen = [String]()
        while let row = try reader.next() { seen.append(string(row["type"])) }
        XCTAssertEqual(seen, ["attachment", "system", "assistant", "user"])
    }

    private func executable(_ code: String) throws -> String {
        let script = root.appendingPathComponent("driver")
        try ("#!/usr/bin/python3\nimport sys,json\ndef send(**m): print(json.dumps(m), flush=True)\n" + code)
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script.path
    }

    func testClaudeHandBeforeOpenAndBeforeDiskFlush() async throws {
        c.state.settings.claudeExecutable = try executable("""
        if "--version" in sys.argv: print("2.1.358 (Claude Code)"); sys.exit(0)
        for line in sys.stdin:
            m = json.loads(line)
            if m["type"] == "control_request":
                send(type="control_response", response={"subtype":"success","request_id":m["request_id"],"response":{}})
            elif m["type"] == "user":
                send(type="command_lifecycle", command_uuid=m["uuid"], state="started")
        """)
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        let id = session.id
        try await c.ensureTerminalCLI(id)
        _ = try await c.promptSession(id, text: "before disk")
        XCTAssertNil(c.sessionFeeds[id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: transcript.path))
        await c.openSessionFeed(session)
        XCTAssertEqual(items.map(\.text), ["before disk"])
        let sent = try XCTUnwrap(items.first)
        let answer = #"{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"reply"}]}}"#
        try answer.write(to: transcript, atomically: true, encoding: .utf8)
        await c.reloadSessionFeed(id)
        XCTAssertEqual(items.map(\.text), ["before disk", "reply"])
        let row: Object = ["type": "user", "uuid": sent.id, "message": ["content": sent.text]]
        c.feed(id) { $0.addClaudeRow(row) }
        XCTAssertEqual(c.sessionFeeds[id]?.items.map(\.id), [sent.id, "m#0"])
        try (jsonText(row) + "\n" + answer).write(to: transcript, atomically: true, encoding: .utf8)
        await c.reloadSessionFeed(id)
        XCTAssertEqual(items.map(\.id), [sent.id, "m#0"])
        c.state.sessions[0].threadID = "another"
        await c.openSessionFeed(session)
        XCTAssertTrue(items.isEmpty)
    }

    func testCodexUserBeforeOpenWithStaleThenCurrentPage() async throws {
        c.state.sessions[0].modelChoice = ModelChoice(provider: .codex, model: "codex", effort: "low")
        let server = HistoryCodex(limit: 1024 * 1024)
        c.client.openSocket = { _ in server.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/fixture", token: "fixture")
        let user: Object = ["type": "userMessage", "id": "u", "content": [["type": "text", "text": "start"]]]
        let answer: Object = ["type": "agentMessage", "id": "a", "text": "reply"]
        // This stand-in looks up the empty turn ID for a thread-wide request.
        server.add(thread: session.threadID, turns: [["id": "", "items": [answer]]])
        for method in ["item/started", "item/completed"] { c.noteCodexFeed(session.id, method, ["item": user, "turnId": ""]) }
        await c.openSessionFeed(session)
        XCTAssertEqual(items.map(\.text), ["start", "reply"])
        server.add(thread: session.threadID, turns: [["id": "", "items": [user, answer]]])
        await c.reloadSessionFeed(session.id)
        XCTAssertEqual(items.map(\.id), ["u", "a"])
    }

    func testCodexPagesCountVisibleItemsAndKeepNewestOutputs() async throws {
        c.state.sessions[0].modelChoice = ModelChoice(provider: .codex, model: "codex", effort: "low")
        let server = HistoryCodex(limit: 1024 * 1024)
        c.client.openSocket = { _ in server.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/fixture", token: "fixture")
        let user: Object = ["type": "userMessage", "id": "u", "content": [["type": "text", "text": "start"]]]
        let hidden: [Object] = Array(repeating: ["type": "hookPrompt"], count: 405)
        let commands: [Object] = (0..<32).map { ["type": "commandExecution", "id": "c\($0)", "command": "list",
                                                "aggregatedOutput": String(repeating: "x", count: 13_000)] }
        server.add(thread: session.threadID, turns: [["id": "", "items": [user] + hidden + commands]])
        await c.openSessionFeed(session)
        XCTAssertEqual(items.first?.text, "start")
        XCTAssertEqual(items.last?.id, "c31")
        XCTAssertNil(c.fullToolOutput(sessionID: session.id, itemID: "c0"))
        XCTAssertEqual(c.fullToolOutput(sessionID: session.id, itemID: "c31")?.count, 13_000)
    }

    func testPiUserDuringHistoryAppearsOnceWithAndWithoutOverlap() async throws {
        let script = try executable("""
        for line in sys.stdin:
            m = json.loads(line)
            if m["type"] == "get_messages":
                user = {"role":"user", "content":"start", "timestamp":1234}
                send(type="message_start", message=user)
                send(type="message_end", message=user)
                send(type="response", command="get_messages", id=m["id"], data={"messages":[user]})
                send(type="response", command="get_messages", id="stale", data={"messages":[]})
                user.update(content="next", timestamp=4567)
                send(type="message_start", message=user)
                send(type="message_end", message=user)
        """)
        c.state.sessions[0].modelChoice = ModelChoice(provider: .pi, model: "a/b", effort: "low")
        let id = session.id, feed = SessionFeed(sessionID: id, threadID: session.threadID)
        feed.held = []; c.sessionFeeds[id] = feed
        try await c.terminals?.launch(session) { LaunchPlan(arguments: [script], workingDirectory: "/tmp", environment: ["PATH": "/usr/bin:/bin"]) }
        let agent = try XCTUnwrap((c.terminals as? AgentRuns)?.headless[id] as? HeadlessPi)
        agent.askForHistory()
        for _ in 0..<250 where items.last?.text != "next" { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(items.map(\.text), ["start", "next"])
    }
}
