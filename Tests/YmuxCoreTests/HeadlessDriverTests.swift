import XCTest
import YmuxProtocol
@testable import YmuxCore

/// Claude Code and Pi without a terminal, against stand-ins that speak their protocols as the real ones do
/// (`ymux-probe --session-feed` runs the real ones), and what the panel makes of Codex's items.
@MainActor final class HeadlessDriverTests: XCTestCase {
    private var root: URL!, c: Coordinator!
    private var id = "", thread = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-driver-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("work"), withIntermediateDirectories: true)
        c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.terminals = FakeTerminals()
        c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
        let work = root.appendingPathComponent("work").path
        var session = Session(projectID: work, title: "Worker", workspace: work, manager: false)
        session.threadID = UUID().uuidString.lowercased(); session.headless = true
        session.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
        c.state.sessions = [session]; id = session.id; thread = session.threadID
    }
    override func tearDown() async throws {
        c.terminals?.stopAll()
        try? FileManager.default.removeItem(at: root)
    }
    private func until(_ what: String, _ check: () -> Bool) async throws {
        for _ in 0..<600 { if check() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out: \(what)"); throw YmuxError.message(what)
    }
    private func script(_ name: String, _ text: String) throws -> String {
        let file = root.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file.path
    }
    private var session: Session { c.state.sessions[0] }
    private var feed: [AgentFeedItem] { c.liveOutput.feedState(for: id).items }
    private var status: String? { c.liveOutput.feedState(for: id).activeStatus }
    private func texts(_ kind: AgentFeedItem.Kind) -> [String] { feed.filter { $0.kind == kind }.map(\.text) }
    /// What the stand-in was started with and what it read, one JSON value per line.
    private var log: [Any] {
        ((try? String(contentsOf: root.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
    }
    private func startClaude() async throws {
        c.state.settings.claudeExecutable = try script("claude", Self.claude)
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "STANDIN_LOG": root.appendingPathComponent("log").path,
                                 "STANDIN_HISTORY": c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(session.workspace)).path]
        try await c.ensureTerminalCLI(id)
        await c.loadSessionFeed(id)
    }
    private func idle() async throws { try await until("idle") { session.activeTurn == nil && session.activity == "Idle" && status == nil } }

    func testClaudeTurnsAndTheirHistory() async throws {
        try await startClaude()
        let args = try XCTUnwrap(log.first as? [String])
        XCTAssertTrue(args.contains("-p")); XCTAssertFalse(args.contains("--plugin-dir")); XCTAssertEqual(args.firstIndex(of: "--session-id").map { args[$0 + 1] }, thread)

        let first = try await c.promptSession(id, text: "Say hello")
        XCTAssertEqual(first, .started)
        try await until("the turn") { session.reportedTurnStatus == "completed" && texts(.assistant) == ["Hello there."] }; try await idle()
        XCTAssertEqual(session.latestOutput, "Hello there."); XCTAssertEqual(texts(.user), ["Say hello"])
        XCTAssertEqual(texts(.thought), ["A greeting."])

        // A message during a turn goes into it.
        let waiting = try await c.promptSession(id, text: "Wait for me")
        XCTAssertEqual(waiting, .started); XCTAssertNotNil(session.activeTurn); let turn = session.activeTurn
        try await until("what it does") { status == "Running command…" }
        let more = try await c.promptSession(id, text: "Go on")
        XCTAssertEqual(more, .steered); XCTAssertTrue(session.activeTurn == turn || session.activeTurn == nil)
        try await until("the rest") { feed.last?.text == "Went on." }; try await idle()
        XCTAssertEqual(texts(.user), ["Say hello", "Wait for me", "Go on"])
        XCTAssertEqual(feed.first { $0.kind == .tool }?.output, "slept")

        // The panel opened later has the same from the history file.
        let live = feed
        await c.reloadSessionFeed(id)
        XCTAssertEqual(feed.map(\.id), live.map(\.id)); XCTAssertEqual(feed.map(\.text), live.map(\.text)); XCTAssertEqual(feed.map(\.output), live.map(\.output))
    }

    func testHeadlessClaudeDiscussionPromptStartsAndSteersExactlyOnce() async throws {
        c.state.sessions[0].manager = true
        try await startClaude()
        _ = try await c.promptSession(id, text: "Wait for me")
        try await until("running") { status == "Running command…" }
        let steer = try await c.promptSession(id, text: "Go on")
        XCTAssertEqual(steer, .steered)
        try await until("the reply") { session.reportedTurnStatus == "completed" }
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Wait for me", "Go on", "Went on."])
        XCTAssertEqual(c.managerDiscussion.map(\.kind), ["reply", "reply", "message"])
        _ = try await c.promptSession(id, text: "/clear")
        XCTAssertTrue(c.managerDiscussion.isEmpty)
    }

    func testClaudeInspectionUsesFinalDeltaOnceAndCachesControl() async throws {
        try await startClaude()
        _ = try await c.promptSession(id, text: "Measure")
        try await until("usage") { self.c.ledger(self.id).calls.count == 1 && self.session.activeTurn == nil }
        let log = c.ledger(id)
        XCTAssertEqual(log.calls.first?.output, 83)
        XCTAssertEqual(log.calls.first?.ttftMs, 120)
        XCTAssertEqual(log.calls.first?.turnDurationMs, 15000)
        XCTAssertNil(log.meter.ceiling)
        let request = SessionInspectRequest(sessionID: id, threadID: thread, tab: "context")
        for _ in 0..<2 { _ = try await c.inspectSession(request) }
        XCTAssertEqual(log.meter.ceiling, 400000)
        XCTAssertEqual(self.log.compactMap { ($0 as? Object)?["context"] as? String }, ["summary"])
    }

    func testClaudeAsksIsStoppedAndCleared() async throws {
        try await startClaude()
        _ = try await c.promptSession(id, text: "Touch a file")
        try await until("the approval") { c.attention.count == 1 }
        XCTAssertEqual(c.attention[0].card?.command, "touch a"); XCTAssertNotNil(c.headlessBlocker(id), "It waits for an answer")
        try await c.answer(c.attention[0], response: ["decision": "allow_once"])
        try await until("what it was told") { feed.last?.text == "It said allow." }; try await idle(); XCTAssertTrue(c.attention.isEmpty)
        _ = try await c.promptSession(id, text: "Touch a file")
        try await until("the approval") { c.attention.count == 1 }
        try await c.answer(c.attention[0], response: ["decision": "deny"])
        try await until("what it was told") { feed.last?.text == "It said deny." }; try await idle()

        _ = try await c.promptSession(id, text: "Wait for me")
        try await until("what it does") { status == "Running command…" }
        XCTAssertEqual(c.headlessBlocker(id), "It's working; wait for it to finish.")
        try await c.interrupt(id)
        try await until("the stop") { session.reportedTurnStatus == "interrupted" && !feed.contains { $0.toolStatus == .inProgress } }; try await idle()

        _ = try await c.promptSession(id, text: "/clear")
        try await until("the new conversation") { session.threadID != thread }
        XCTAssertEqual(session.previousThreadIDs, [thread])
        try await until("an empty panel") { feed.isEmpty }
        _ = try await c.promptSession(id, text: "Say hello")
        try await until("the answer") { feed.last?.text == "Hello there." }
    }

    /// Hibernating it would lose a scheduled prompt, so ymux has to know of them.
    func testClaudesSchedulesAreKnownFromStop() async throws {
        try await startClaude()
        _ = try await c.promptSession(id, text: "Say hello"); try await until("the turn") { session.reportedTurnStatus == "completed" }; try await idle()
        XCTAssertEqual(c.claudeSessionWork(id), .none)
        _ = try await c.promptSession(id, text: "Schedule it")
        try await until("the schedule") { if case .some(let items) = c.claudeSessionWork(id) { items.first?.hasPrefix("scheduled prompt: Check the oven") == true } else { false } }
    }

    func testClaudeEndingByItselfSaysWhy() async throws {
        try await startClaude()
        _ = try? await c.promptSession(id, text: "Crash")
        try await until("the panel says so") { feed.last?.title == "Claude Code ended by itself (exit status 3)" }
        XCTAssertTrue(feed.last?.text.hasPrefix("out of memory") == true); XCTAssertNil(status); XCTAssertFalse(feed.contains { $0.toolStatus == .inProgress })
        XCTAssertEqual((c.terminals as? AgentRuns)?.isRunning(id), false)
        // The next message starts it again, on the same conversation.
        _ = try await c.promptSession(id, text: "Say hello")
        try await until("the answer") { feed.last?.text == "Hello there." }
        let starts = log.compactMap { $0 as? [String] }.filter { $0.contains("-p") }
        XCTAssertEqual(starts.count, 2); XCTAssertEqual(session.threadID, thread)
    }

    func testPisEventsAndDialogs() async throws {
        let pi = try script("pi", Self.pi)
        c.state.sessions[0].modelChoice = ModelChoice(provider: .pi, model: "a/b", effort: "low")
        c.sessionFeeds[id] = SessionFeed(sessionID: id, threadID: thread)
        try await c.terminals?.launch(session) { LaunchPlan(arguments: [pi], workingDirectory: "/tmp", environment: ["PATH": "/usr/bin:/bin"]) }
        let agent = try XCTUnwrap((c.terminals as? AgentRuns)?.headless[id] as? HeadlessPi)
        agent.askForHistory()
        try await until("the history") { feed.count == 2 }
        XCTAssertEqual(feed.map(\.text), ["Hi", "Hello."])
        // The stand-in goes on with a turn that asks.
        try await until("the question") { c.attention.count == 1 && status == "Running survey…" }
        let survey = try XCTUnwrap(feed.first { $0.id == "1" })
        XCTAssertTrue(survey.hasKnownTimestamp)
        XCTAssertGreaterThan(survey.timestamp, Date().addingTimeInterval(-60))
        XCTAssertEqual(c.attention[0].card?.questions.first?.prefill, "12 posts")
        try await c.answer(c.attention[0], response: ["answers": ["answer": ["answers": ["15 posts"]]]])
        try await until("the turn's end") { status == nil && feed.last?.text == "You said 15 posts." }
        XCTAssertTrue(c.attention.isEmpty); XCTAssertEqual(feed.first { $0.kind == .tool }?.toolStatus, .completed)
    }

    func testCodexCompactionAndReview() throws {
        c.state.sessions[0].modelChoice = ModelChoice(provider: .codex, model: "codex", effort: "high")
        let feed = SessionFeed(sessionID: id, threadID: thread)
        c.sessionFeeds[id] = feed
        let log = c.ledger(id)
        log.begin("turn")
        log.record(.init(id: "a", turnID: "turn", prompt: 115000, output: 500))
        let marker: Object = ["type": "contextCompaction", "id": "compacted"]
        c.noteCodexFeed(id, "item/started", ["item": marker])
        c.noteCodexCompaction(0, threadID: thread, turnID: "turn")
        c.noteCodexFeed(id, "item/completed", ["item": marker])
        c.noteCodexFeed(id, "thread/tokenUsage/updated", ["turnId": "turn", "tokenUsage":
            ["last": ["inputTokens": 18500, "outputTokens": 12, "cachedInputTokens": 0]]])
        XCTAssertNil(log.calls.last?.drop)
        XCTAssertTrue(feed.items.first?.subtitle?.contains("115") == true)
        c.noteCodexFeed(id, "item/autoApprovalReview/completed", ["targetItemId": "t",
             "review": ["status": "approved", "riskLevel": "low", "rationale": "Read only"]])
        c.noteCodexFeed(id, "item/completed", ["item": ["type": "commandExecution", "id": "t", "command": "pwd"]])
        XCTAssertEqual(feed.items.last?.decision?.reason, "Read only")
        XCTAssertEqual(feed.items.last?.decision?.risk, "low")
    }

    func testClaudeApprovalMetadataByTool() throws {
        let feed = SessionFeed(sessionID: id, threadID: thread)
        let args: Object = ["file_path": "a.swift", "offset": 5, "limit": 20]
        let request: Object = ["id": "t", "type": "tool_use", "name": "Read", "input": args]
        feed.addClaudeRow(["type": "assistant", "message": ["id": "m", "content": [request]] as Object])
        let metadata: [Object] = [["id": "other"], ["id": "t", "permission_decision": ["source": "rule", "decision": "allow"]]]
        let result: Object = ["type": "tool_result", "tool_use_id": "t", "content": "中文"]
        feed.addClaudeRow(["type": "user", "message": ["content": [result]], "tool_result_meta": metadata])
        let tool = try XCTUnwrap(feed.items.first)
        XCTAssertEqual(tool.decision?.source, "rule")
        XCTAssertEqual(tool.decision?.decision, "allow")
        XCTAssertEqual(tool.outputBytes, 6)
        XCTAssertEqual(tool.argumentBytes, jsonText(args).utf8.count)
        XCTAssertEqual(tool.readOffset, 5)
        XCTAssertEqual(tool.readLimit, 20)
    }

    func testToolBatchesAtCodexAndPiCallBoundaries() throws {
        let log = c.ledger(id)
        func usage(_ input: Int) {
            c.noteCodexFeed(id, "thread/tokenUsage/updated", ["turnId": "codex", "tokenUsage": [
                "last": ["inputTokens": input, "outputTokens": 20], "total": ["totalTokens": input + 20]]])
        }
        usage(1000)
        for tool in ["x", "x", "y"] {
            c.noteCodexFeed(id, "item/completed", ["item": ["type": "commandExecution", "id": tool]])
        }
        usage(2000)
        XCTAssertEqual(log.calls.last?.toolIDs, ["x", "y"])
        XCTAssertEqual(log.calls.last?.delta, 980)

        c.piMessage(["role": "user"], id: id, history: true)
        c.piMessage(["role": "assistant", "usage": ["input": 2000, "output": 10]], id: id, history: true)
        for tool in ["p", "q"] {
            c.piMessage(["role": "toolResult", "toolCallId": tool, "toolName": "read"], id: id, history: true)
        }
        c.piMessage(["role": "assistant", "usage": ["input": 3010, "output": 10]], id: id, history: true)
        XCTAssertEqual(log.calls.last?.toolIDs, ["p", "q"])
        XCTAssertEqual(log.calls.last?.delta, 1000)
    }

    func testCodexItems() throws {
        let shown = SessionFeed(sessionID: "s", threadID: "t")
        func items(_ item: Object) -> [AgentFeedItem] { c.codexFeedItems(item, feed: shown) }
        let command = try XCTUnwrap(items(["type": "commandExecution", "id": "1", "command": "/bin/zsh -lc 'swift build'", "cwd": "/w", "status": "failed", "exitCode": 1, "durationMs": 12500, "aggregatedOutput": "error: no"]).first)
        XCTAssertEqual(command.exitCode, 1); XCTAssertEqual(command.durationMs, 12500)
        XCTAssertEqual(command.title, "swift build"); XCTAssertEqual(command.toolStatus, .failed); XCTAssertEqual(command.output, "error: no")
        let edits = items(["type": "fileChange", "id": "2", "status": "completed", "changes": [
            ["path": "/w/a.md", "kind": ["type": "update"] as Object, "diff": "@@ -1,2 +1,2 @@\n one\n-two\n+three"], ["path": "/w/b.md", "kind": ["type": "add"] as Object, "diff": "new"]] as [Object]])
        XCTAssertEqual(edits.map(\.title), ["Edit a.md", "Write b.md"]); XCTAssertEqual(Set(edits.map(\.id)).count, 2)
        XCTAssertEqual(edits[0].diffOld, "one\ntwo"); XCTAssertEqual(edits[0].diffNew, "one\nthree")
        XCTAssertEqual(items(["type": "agentMessage", "id": "3", "text": "Done."]).map(\.kind), [.assistant])
        XCTAssertTrue(items(["type": "agentMessage", "id": "4", "text": ""]).isEmpty); XCTAssertTrue(items(["type": "somethingNew", "id": "5"]).isEmpty)
    }

    // MARK: Stand-ins

    private static let claude = """
    #!/usr/bin/python3
    import json, os, sys, uuid
    args = sys.argv[1:]
    with open(os.environ["STANDIN_LOG"], "a") as f: f.write(json.dumps(args) + "\\n")
    if "--version" in args: print("2.1.358 (Claude Code)"); sys.exit(0)
    if "-p" not in args: sys.exit(1)
    def option(name): return args[args.index(name) + 1] if name in args else None
    thread = option("--session-id") or option("--resume")
    messages, turn, asked = 0, None, {}
    def send(m): sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
    def row(kind, content, **more):
        m = {"type": kind, "uuid": str(uuid.uuid4()), "session_id": thread, "parent_tool_use_id": None, "message": {"role": kind, "content": content}}
        m.update(more.pop("top", {})); m["message"].update(more); send(m); save(m)
    def save(m):
        folder = os.environ["STANDIN_HISTORY"]; os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, thread + ".jsonl"), "a") as f: f.write(json.dumps(m) + "\\n")
    def says(block, delta=None):
        global messages
        messages += 1; key = "msg_%s_%d" % (thread[:8], messages)
        if delta:
            half = len(delta[1]) // 2
            for part in (delta[1][:half], delta[1][half:]):
                send({"type": "stream_event", "parent_tool_use_id": None, "api_message_id": key, "event": {"type": "content_block_delta", "index": 0, "delta": {delta[0]: part}}})
        row("assistant", [block], id=key, model="claude-haiku-5-5")
    def text(t): says({"type": "text", "text": t}, ("text", t))
    def tool(key, name, given): says({"type": "tool_use", "id": key, "name": name, "input": given})
    def result(key, t): row("user", [{"type": "tool_result", "tool_use_id": key, "content": t}])
    def stop(crons=[]): send({"type": "control_request", "request_id": str(uuid.uuid4()), "request": {"subtype": "hook_callback", "callback_id": "stop", "input": {"hook_event_name": "Stop", "session_crons": crons, "permission_mode": "default"}}})
    def end(answer, crons=[], **more):
        global turn
        if not more: stop(crons)
        turn = None; send(dict({"type": "result", "subtype": "success", "is_error": False, "result": answer, "stop_reason": "end_turn", "session_id": thread}, **more))
    def life(key, state): send({"type": "command_lifecycle", "command_uuid": key, "state": state})
    for line in sys.stdin:
        m = json.loads(line)
        if m["type"] == "control_request":
            kind = m["request"]["subtype"]
            if kind == "get_context_usage":
                with open(os.environ["STANDIN_LOG"], "a") as f: f.write(json.dumps({"context": m["request"]["detail"]}) + "\\n")
                send({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": {"rawMaxTokens": 400000}}})
                continue
            send({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": {"current_permission_mode": "default", "models": []}}})
            if kind == "interrupt" and turn: result("w", "stopped"); end("", stop_reason=None)
        elif m["type"] == "control_response":
            key = m["response"]["request_id"]
            if asked.pop(key, None):
                said = m["response"]["response"]["behavior"]; result("t", "ok"); text("It said %s." % said); end("It said %s." % said)
        elif m["type"] == "user":
            said, key = m["message"]["content"], m["uuid"]
            if said == "/clear":
                send({"type": "conversation_reset"}); thread = str(uuid.uuid4())
                send({"type": "system", "subtype": "init", "session_id": thread, "permissionMode": "default"}); send({"type": "result", "subtype": "success", "is_error": False, "result": "", "session_id": thread}); continue
            if turn:
                life(key, "queued"); result("w", "slept"); save({"type": "attachment", "uuid": str(uuid.uuid4()), "attachment": {"type": "queued_command", "commandMode": "prompt", "prompt": said, "source_uuid": key}})
                text("Went on."); end("Went on."); continue
            turn = key; life(key, "started"); send({"type": "system", "subtype": "init", "session_id": thread, "permissionMode": "default"})
            save({"type": "user", "uuid": key, "message": {"role": "user", "content": said}})
            if "Measure" in said:
                send({"type": "stream_event", "ttft_ms": 120, "event": {"type": "message_start", "message": {"id": "m", "usage": {"input_tokens": 1000}}}})
                for chunk in ["a", "b"]: row("assistant", [{"type":"text","text":chunk}], id="m", usage={"input_tokens":1000,"output_tokens":6})
                for _ in range(2): send({"type":"stream_event","api_message_id":"m","event":{"type":"message_delta","usage":{"output_tokens":83},"delta":{"stop_reason":"end_turn"}}})
                end("ab", duration_ms=15000)
            elif "Wait" in said: tool("w", "Bash", {"command": "sleep 60"})
            elif "Touch" in said:
                tool("t", "Bash", {"command": "touch a"}); ask = str(uuid.uuid4()); asked[ask] = True
                send({"type": "control_request", "request_id": ask, "request": {"subtype": "can_use_tool", "tool_name": "Bash", "tool_use_id": "t", "input": {"command": "touch a"}}})
            elif "Schedule" in said:
                tool("c", "CronCreate", {"prompt": "Check the oven"}); result("c", "ok"); text("Scheduled.")
                end("Scheduled.", [{"id": "1", "prompt": "Check the oven", "recurring": True}])
            elif "Crash" in said: tool("x", "Bash", {"command": "exit"}); sys.stderr.write("out of memory\\n"); sys.exit(3)
            else: says({"type": "thinking", "thinking": "A greeting."}, ("thinking", "A greeting.")); text("Hello there."); end("Hello there.")
    """

    private static let pi = """
    #!/usr/bin/python3
    import json, sys
    def send(**m): sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
    for line in sys.stdin:
        m = json.loads(line)
        if m["type"] == "get_messages":
            send(type="response", command="get_messages", id=m["id"], success=True, data={"messages": [{"role": "user", "content": "Hi"}, {"role": "assistant", "content": [{"type": "text", "text": "Hello."}]}]})
            send(type="agent_start")
            send(type="message_end", message={"role":"assistant", "timestamp":1000, "content":[{"type":"toolCall","name":"survey","id":"1","arguments":{}}]})
            send(type="tool_execution_start", toolName="survey", toolCallId="1", args={})
            send(type="extension_ui_request", id="d", method="editor", title="How many?", prefill="12 posts")
        elif m["type"] == "extension_ui_response":
            answer = "You said %s." % m["value"]
            send(type="tool_execution_end", toolCallId="1", toolName="survey", result={"content": [{"type": "text", "text": m["value"]}]}, isError=False)
            send(type="message_start", message={"role": "assistant"})
            for part in (answer[:5], answer[5:]): send(type="message_update", assistantMessageEvent={"type": "text_delta", "contentIndex": 0, "delta": part})
            send(type="message_end", message={"role": "assistant", "content": [{"type": "text", "text": answer}]}); send(type="agent_end")
    """
}
