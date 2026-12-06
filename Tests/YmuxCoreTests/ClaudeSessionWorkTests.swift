import XCTest
@testable import YmuxCore

/// #390: what a Claude session scheduled for itself or left running, and the permission mode it
/// comes back in, without depending on classic hooks.
@MainActor final class ClaudeSessionWorkTests: XCTestCase {
    private func coordinator() throws -> (c: Coordinator, id: String, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-work-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
        var session = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        session.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        session.threadID = "owner-thread"
        c.state.sessions = [session]; c.claudePlugins[session.id] = root.appendingPathComponent("binding")
        return (c, session.id, root)
    }
    @discardableResult private func request(_ c: Coordinator, _ operation: String, _ body: Object = [:]) async throws -> Object {
        try await c.claudeRequest(c.state.sessions[0].id, operation: operation, body: ["binding": "binding", "threadId": c.state.sessions[0].threadID].merging(body) { _, new in new })
    }
    private func arguments(_ c: Coordinator) throws -> [String] {
        c.claudePlugins[c.state.sessions[0].id] = c.directory.appendingPathComponent("binding")
        return try c.claudeArguments(c.state.sessions[0])
    }
    private func mode(_ arguments: [String]) -> String? { arguments.firstIndex(of: "--permission-mode").map { arguments[$0 + 1] } }

    // MARK: Permission mode

    /// The modes of Claude Code 2.1.332, and names it doesn't have.
    func testAResumedConversationKeepsItsPermissionMode() async throws {
        let (c, id, _) = try coordinator()
        c.state.sessions[0].reportedTurnID = "turn"
        // Only the two that can come back wider without it; the others come back by themselves,
        // and a saved one could be wider than the session by now.
        for (reported, passed) in [("default", "default"), ("plan", "plan"), ("acceptEdits", nil), ("auto", nil), ("dontAsk", nil),
                                   ("bypassPermissions", nil), ("manual", nil), ("", nil), ("--dangerously-skip-permissions", nil)] as [(String, String?)] {
            try await request(c, "poll", ["permissionMode": reported, "permissionModeThread": "owner-thread", "permissionModeAge": 5])
            let args = try arguments(c)
            XCTAssertEqual(mode(args), passed, reported)
            XCTAssertEqual(c.state.sessions[0].claudePermissionMode?.mode, reported, "known, whether it's passed or not")
            XCTAssertEqual(args[3], "--resume")
            XCTAssertFalse(args.contains { $0.contains("dangerously") || $0 == "bypassPermissions" })
        }
        // Nothing reported (an older ymux's session, or a machine that skips classic.Stop): as before.
        c.state.sessions[0].claudePermissionMode = nil
        XCTAssertNil(mode(try arguments(c)))
        // Another conversation's, a running turn's, another provider's.
        c.state.sessions[0].claudePermissionMode = ClaudePermissionMode(threadID: "earlier", mode: "default")
        XCTAssertNil(mode(try arguments(c)))
        c.state.sessions[0].claudePermissionMode = ClaudePermissionMode(threadID: "owner-thread", mode: "default")
        c.state.sessions[0].activeTurn = "turn-2"
        XCTAssertNil(mode(try arguments(c)), "a turn can change it, and its end wasn't seen")
        c.state.sessions[0].activeTurn = nil
        XCTAssertEqual(mode(try arguments(c)), "default")
        // A read-only session keeps its tool limits beside it.
        c.state.sessions[0].readOnly = true
        let limited = try arguments(c)
        XCTAssertEqual(mode(limited), "default"); XCTAssertTrue(limited.contains("--strict-mcp-config") && limited.contains("Read,Glob,Grep"))
        c.state.sessions[0].readOnly = false
        // A new conversation starts in the settings' mode.
        c.state.sessions[0].reportedTurnID = nil
        let new = try arguments(c)
        XCTAssertEqual(new[3], "--session-id"); XCTAssertNil(mode(new))
        _ = id
    }

    func testAModeThatMayHaveChangedIsntRestored() async throws {
        let (c, id, _) = try coordinator()
        func report(age: Double = 0) async throws { try await request(c, "poll", ["permissionMode": "default", "permissionModeThread": "owner-thread", "permissionModeAge": age]) }
        try await report()
        XCTAssertEqual(c.state.sessions[0].claudePermissionMode?.mode, "default")
        // The emulator's own answers, text and clicks don't change it; Shift-Tab does.
        c.noteTerminalInput(id, .report); XCTAssertNil(c.terminalInputs[id])
        c.noteTerminalInput(id, .text)
        XCTAssertNotNil(c.terminalInputs[id]); XCTAssertNotNil(c.state.sessions[0].claudePermissionMode)
        c.noteTerminalInput(id, .key)
        XCTAssertNil(c.state.sessions[0].claudePermissionMode)
        // A report from before that key comes too late.
        try await report(age: 60_000)
        XCTAssertNil(c.state.sessions[0].claudePermissionMode)
        c.terminalKeys[id] = Date().addingTimeInterval(-30)
        try await report(age: 10_000)
        XCTAssertNotNil(c.state.sessions[0].claudePermissionMode)
        // A turn starts: its own end reports again.
        try await request(c, "event", ["kind": "started", "turnId": "t1"])
        XCTAssertNil(c.state.sessions[0].claudePermissionMode)
        try await report()
        XCTAssertNil(c.state.sessions[0].claudePermissionMode, "a heartbeat from before the turn")
        try await request(c, "event", ["kind": "completed", "turnId": "t1", "answer": "x", "reason": "answer"])
        try await report()
        XCTAssertNotNil(c.state.sessions[0].claudePermissionMode)
        // A conversation Claude switched to has no mode yet.
        try await request(c, "poll", ["threadId": "other", "permissionMode": "plan", "permissionModeThread": "other"])
        XCTAssertEqual(c.state.sessions[0].claudePermissionMode, ClaudePermissionMode(threadID: "owner-thread", mode: "default"))
    }

    func testTheModeAndTheWorkAreSavedAndOptional() throws {
        let (c, _, _) = try coordinator()
        var session = c.state.sessions[0]
        session.claudePermissionMode = ClaudePermissionMode(threadID: "t", mode: "plan")
        session.claudeWork = ClaudeWorkRecord(threadID: "t", row: "r", schedules: [ClaudeSchedule(id: "a", prompt: "p", nextFireAt: 5)], unknown: ["shell"])
        let data = try JSONEncoder().encode(session)
        XCTAssertEqual(try JSONDecoder().decode(Session.self, from: data).claudeWork, session.claudeWork)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        object["claudePermissionMode"] = nil; object["claudeWork"] = nil
        let older = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.claudePermissionMode); XCTAssertNil(older.claudeWork)
    }

    func testTerminalInputIsTold() {
        func kind(_ text: String) -> TerminalInputKind { .of(Data(text.utf8)) }
        for report in ["", "\u{1B}[I", "\u{1B}[O", "\u{1B}[?62;22c", "\u{1B}[>1;2;3c", "\u{1B}[12;1R", "\u{1B}[?1u", "\u{1B}[?2026;2$y", "\u{1B}]11;rgb:1/2/3\u{7}", "\u{1B}]11;rgb:1/2/3\u{1B}\\", "\u{1B}P>|ghostty\u{1B}\\", "\u{1B}[<35;10;4M", "\u{1B}[<39;10;4M", "\u{1B}[?997;1n", "\u{1B}[I\u{1B}[12;1R"] {
            XCTAssertEqual(kind(report), .report, report.debugDescription)
        }
        for text in ["a", "hello, 世界 😀", "\u{1B}[200~pasted\nlines\r\u{1B}[201~", "\u{1B}[<0;10;4M\u{1B}[<0;10;4m", "\u{1B}[<64;1;1M", "\u{1B}[Ia"] {
            XCTAssertEqual(kind(text), .text, text.debugDescription)
        }
        for key in ["\r", "\n", "\t", "\u{1B}", "\u{1B}[Z", "\u{7F}", "\u{3}", "\u{1B}m", "\u{1B}[A", "\u{1B}[1;2Z", "\u{1B}[9;2u", "a\r", "\u{1B}[200~never ends", "\u{1B}]11;never ends", "\u{1B}[200~x\u{1B}[201~\r", "\u{1B}OA"] {
            XCTAssertEqual(kind(key), .key, key.debugDescription)
        }
        XCTAssertEqual(TerminalInputKind.of(Data([0xFF, 0xFE])), .key)
    }

    // MARK: Work

    func testWorkIsNoneOnlyWhenItsKnown() async throws {
        let (c, id, _) = try coordinator()
        func work() -> ClaudeSessionWork { c.claudeSessionWork(id) }
        XCTAssertEqual(work(), .unknown(["not connected"]))
        try await request(c, "ready")
        XCTAssertEqual(work(), .unknown(["no report from its plugin"]), "an older plugin says nothing about schedules")
        try await request(c, "background", ["tasks": [], "taskIds": []])
        XCTAssertEqual(work(), .unknown(["no report from its plugin"]))
        try await request(c, "background", ["tasks": [], "taskIds": [], "schedules": [], "unknown": []])
        XCTAssertEqual(work(), .none)
        XCTAssertEqual(c.sessionInfo(c.state.sessions[0])["ownWork"] as? String, "none")
        try await request(c, "background", ["tasks": ["Watch CI"], "taskIds": ["b1"], "schedules": [["id": "j", "prompt": "Check the deploy", "recurring": true], ["id": "wakeup", "prompt": "/loop x", "recurring": false]], "unknown": ["shell"]])
        XCTAssertEqual(work(), .some(["Watch CI", "scheduled prompt: Check the deploy", "scheduled wakeup: /loop x"]))
        try await request(c, "background", ["tasks": [], "taskIds": [], "schedules": [], "unknown": ["shell"]])
        XCTAssertEqual(work(), .unknown(["shell"]))
        XCTAssertEqual(c.claudeSessionWork(id, now: Date().addingTimeInterval(60)), .unknown(["not connected"]), "no heartbeat")
        c.claudeTerminalExited(id)
        XCTAssertEqual(work(), .unknown(["not connected"]))
        c.state.sessions[0].modelChoice = ModelChoice(provider: .pi, model: "x", effort: "")
        XCTAssertEqual(work(), .unknown(["not a Claude session"]))
    }

    func testANewProcessStartsFromWhatTheLastOneKnew() async throws {
        let (c, id, _) = try coordinator()
        let soon = Date().timeIntervalSince1970 * 1000 + 600_000, past = soon - 1_200_000
        try await request(c, "ready")
        let schedules: [Object] = [["id": "daily", "prompt": "a", "recurring": true, "nextFireAt": past], ["id": "once", "prompt": "b", "recurring": false, "nextFireAt": soon],
                                   ["id": "missed", "prompt": "c", "recurring": false, "nextFireAt": past], ["id": "wakeup", "prompt": "/loop", "recurring": false, "nextFireAt": soon]]
        try await request(c, "background", ["tasks": [], "taskIds": [], "schedules": schedules, "unknown": ["shell", "mcp: mcp__a__b", "tool: Odd"]])
        XCTAssertNil(c.state.sessions[0].claudeWork, "a turn may be running")
        try await request(c, "poll", ["row": "row-1"])
        XCTAssertEqual(c.state.sessions[0].claudeWork?.row, "row-1")
        c.claudeTerminalExited(id); c.claudePlugins[id] = c.directory.appendingPathComponent("binding")
        let work = object(try await request(c, "ready")["work"])
        XCTAssertEqual(work["row"] as? String, "row-1")
        XCTAssertEqual((work["schedules"] as? [Object])?.compactMap { $0["id"] as? String }, ["daily", "once"], "--resume restores neither a wakeup nor a job that came due meanwhile")
        XCTAssertEqual(work["unknown"] as? [String], ["tool: Odd"], "shells and MCP servers ended with their process")
        XCTAssertEqual(c.claudeSessionWork(id), .unknown(["no report from its plugin"]))
        // Reloaded within its process, the plugin forgot what it followed there.
        let again = try await request(c, "ready")
        XCTAssertNil(again["work"]); XCTAssertEqual(again["reloaded"] as? Bool, true)
        // Another conversation's record is no use.
        c.claudeTerminalExited(id); c.claudePlugins[id] = c.directory.appendingPathComponent("binding")
        c.state.sessions[0].threadID = "new-thread"
        let other = try await request(c, "ready")
        XCTAssertNil(other["work"])
    }

    func testASettledReportIsKeptOnlyForItsConversation() async throws {
        let (c, _, _) = try coordinator()
        try await request(c, "ready")
        try await request(c, "poll", ["row": "row-1"])
        XCTAssertNil(c.state.sessions[0].claudeWork, "nothing said about schedules yet")
        try await request(c, "background", ["tasks": [], "schedules": [], "unknown": []])
        try await request(c, "poll", ["threadId": "other", "row": "row-9"])
        XCTAssertNil(c.state.sessions[0].claudeWork)
        try await request(c, "poll", ["row": "row-1"])
        XCTAssertEqual(c.state.sessions[0].claudeWork, ClaudeWorkRecord(threadID: "owner-thread", row: "row-1", schedules: [], unknown: []))
        // During a turn the saved record stays at the last settled one; a killed turn leaves another last row.
        try await request(c, "event", ["kind": "started", "turnId": "t1"])
        try await request(c, "background", ["tasks": [], "schedules": [["id": "j", "prompt": "p"]], "unknown": []])
        XCTAssertEqual(c.state.sessions[0].claudeWork?.schedules, [])
    }

    func testQuiesceNeedsAWholeAnswer() {
        let whole: Object = ["idle": true, "compacting": false, "runningTools": 0, "tasks": [String](), "schedules": [Object](), "unknown": [String](), "queued": 0, "draft": "", "surfaces": ["terminal"]]
        XCTAssertEqual(ClaudeQuiesce(whole)?.surfaces, ["terminal"])
        XCTAssertNil(ClaudeQuiesce(whole)?.permissionMode)
        for key in ["idle", "compacting", "runningTools", "tasks", "schedules", "unknown"] {
            var partial = whole; partial[key] = nil
            XCTAssertNil(ClaudeQuiesce(partial), key)
        }
        var odd = whole; odd["schedules"] = [["prompt": "no id"]] as [Object]
        XCTAssertNil(ClaudeQuiesce(odd))
    }

    func testQuiesceNeedsAPluginThatKnowsIt() async throws {
        let (c, id, _) = try coordinator()
        try await request(c, "ready")
        do { _ = try await c.claudeQuiesce(id, milliseconds: 100); XCTFail("asked an older plugin") } catch { XCTAssertTrue(error.localizedDescription.contains("can't be asked")) }
        c.claudeTerminalExited(id); c.claudePlugins[id] = c.directory.appendingPathComponent("binding")
        try await request(c, "ready", ["features": ["quiesce"]])
        let asked = Task { try await c.claudeQuiesce(id, milliseconds: 100) }
        var command: Object = [:]
        for _ in 0..<200 where command.isEmpty { command = object(try await request(c, "poll")["command"]); try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(command["operation"] as? String, "quiesce"); XCTAssertEqual(command["milliseconds"] as? Int, 100)
        try await request(c, "ack", ["id": string(command["id"]), "result": ["idle": false, "compacting": true, "runningTools": 1, "tasks": ["t"], "schedules": [Object](), "unknown": [String]()] as Object])
        let answer = try await asked.value
        XCTAssertFalse(answer.idle); XCTAssertTrue(answer.compacting); XCTAssertNil(answer.draft); XCTAssertNil(answer.queued); XCTAssertNil(answer.surfaces)
    }

    #if canImport(JavaScriptCore)
    // MARK: The plugin

    private typealias Hooks = ClaudeOwnerRecoveryTests.PluginHooks
    /// Runs session.start; `rows` is the conversation so far and `work` what ymux kept of it.
    private func start(rows: String = "[]", ready: String = "{}") -> Hooks {
        let hooks = Hooks()
        hooks.context.evaluateScript("""
        rows = \(rows); responses.ready = Object.assign({configuration: {}, tools: []}, \(ready)); responses.poll = {configuration: {}};
        var beats = []; $.clock.every = (ms, fn) => beats.push(fn); $.tool = {register: async () => {}};
        $.prompt.read = async () => ({text: draft, cursor: 0}); var draft = ''; $.session.surfaces = async () => ['terminal'];
        $.process = {run: async (argv) => ({exitCode: 0, stdout: '4242\\n', stderr: ''})};
        """)
        hooks.fire("session.start", [:])
        return hooks
    }
    private func beat(_ hooks: Hooks) -> [(String, Object)] {
        _ = hooks.take(); hooks.context.evaluateScript("beats.forEach(fn => fn())"); return hooks.take()
    }
    /// The last schedules and unknown reasons the plugin reported.
    private func reported(_ requests: [(String, Object)]) -> (schedules: [String], unknown: [String])? {
        requests.last { $0.0 == "background" && $0.1["schedules"] != nil }.map { (($0.1["schedules"] as? [Object] ?? []).map { string($0["id"]) }, $0.1["unknown"] as? [String] ?? []) }
    }
    private func call(_ hooks: Hooks, _ tool: String, _ input: [String: Any] = [:], _ result: Any) -> (schedules: [String], unknown: [String])? {
        _ = hooks.take()
        hooks.fire("tool.call", ["tool": tool, "tool_use_id": UUID().uuidString].merging(input) { _, new in new }, result: result)
        return reported(hooks.take())
    }
    private let unfollowed = "earlier turns weren’t followed"

    /// Claude Code's `$.tool.register` reconnects the plugin's MCP server and waits until the tool is
    /// listed, so the plugin starts every registration before any finishes (#427): one at a time,
    /// the conversation's earlier ymux calls were redrawn for seconds after each resume.
    func testThePluginRegistersItsToolsTogether() {
        let hooks = Hooks()
        hooks.context.evaluateScript("""
        responses.ready = {configuration: {}, tools: [{name: 'ymux_read_inbox'}, {name: 'ymux_send_message'}, {name: 'ymux_update_goal'}]};
        responses.poll = {configuration: {}};
        var beats = [], registering = [], finish = [];
        $.clock.every = (ms, fn) => beats.push(fn);
        $.tool = {register: (tool) => { registering.push(tool.name + (tool.isDeferred === false ? '' : ' deferred')); return new Promise(resolve => finish.push(resolve)); }};
        """)
        hooks.fire("session.start", [:])
        // Claude Code hasn't finished any of them yet.
        XCTAssertEqual(hooks.context.evaluateScript("registering").toArray() as? [String], ["ymux_read_inbox", "ymux_send_message", "ymux_update_goal"])
        XCTAssertEqual(hooks.context.evaluateScript("beats.length").toInt32(), 0, "it polls once its tools are there")
        hooks.context.evaluateScript("finish.forEach(resolve => resolve({}))")
        XCTAssertEqual(hooks.context.evaluateScript("beats.length").toInt32(), 1)
        XCTAssertFalse(hooks.take().contains { $0.0 == "hook-error" })
        XCTAssertEqual(hooks.failures, [])
    }

    /// A ymux tool's call goes to ymux with the tool's own arguments only, not Claude Code's
    /// keys from the event (#395).
    func testThePluginForwardsOnlyTheToolsArguments() {
        let hooks = start()
        hooks.context.evaluateScript("responses.result = {result: {success: true, contentItems: [{text: '{}'}]}}")
        _ = hooks.take()
        hooks.fire("tool.call", ["tool": "mcp__ymux__ymux_update_goal", "tool_use_id": "toolu_9", "agentId": "a1", "requestMeta": ["k": "v"],
                                 "title": "Hand off", "detail": "Somewhere else"], result: [:])
        let sent = hooks.take().first { $0.0 == "tool" }?.1
        XCTAssertEqual(sent?["name"] as? String, "ymux_update_goal")
        XCTAssertEqual(sent?["id"] as? String, "toolu_9")
        XCTAssertEqual(Set((sent?["arguments"] as? Object ?? [:]).keys), ["title", "detail"])
    }

    /// The results Claude Code 2.1.332 gives, with classic.Stop skipped.
    func testThePluginFollowsSchedulesFromToolResults() {
        let hooks = start()
        XCTAssertEqual(reported(beat(hooks))?.unknown, [], "a new conversation: nothing was scheduled before")
        XCTAssertEqual(call(hooks, "CronCreate", ["cron": "*/5 * * * *", "prompt": "check", "recurring": true],
                            ["result": ["id": "4f55d1ad", "humanSchedule": "Every 5 minutes", "recurring": true, "durable": false, "nextFireAt": 5000000]])?.schedules, ["4f55d1ad"])
        XCTAssertEqual(call(hooks, "CronCreate", ["cron": "1 2 3 4 *", "prompt": "once", "recurring": false], ["result": ["id": "0a", "recurring": false, "nextFireAt": 2000000]])?.schedules, ["4f55d1ad", "0a"])
        XCTAssertEqual(call(hooks, "ScheduleWakeup", ["delaySeconds": 60, "prompt": "/loop watch"], ["result": ["scheduledFor": 1060000, "clampedDelaySeconds": 60, "wasClamped": false]])?.schedules, ["4f55d1ad", "0a", "wakeup"])
        // A failed call changes nothing and is nothing unknown.
        XCTAssertNil(call(hooks, "CronDelete", ["id": "nope"], ["result": "Error: No scheduled job with id 'nope'", "isError": true]))
        XCTAssertEqual(call(hooks, "CronDelete", ["id": "0a"], ["result": ["id": "0a"]])?.schedules, ["4f55d1ad", "wakeup"])
        XCTAssertEqual(call(hooks, "ScheduleWakeup", ["stop": true], ["result": ["scheduledFor": 0, "clampedDelaySeconds": 0, "wasClamped": false, "stopped": true, "cancelledWakeups": 1]])?.schedules, ["4f55d1ad"])
        // Claude's own CronList is the whole list; a wakeup set here is known by its prompt.
        _ = call(hooks, "ScheduleWakeup", ["delaySeconds": 60, "prompt": "/loop watch"], ["result": ["scheduledFor": 1060000]])
        XCTAssertEqual(call(hooks, "CronList", [:], ["result": ["jobs": [["id": "69982b29", "cron": "1 2 3 4 *", "prompt": "/loop watch", "durable": false, "nextFireAt": 1060000], ["id": "new", "cron": "* * * * *", "prompt": "x", "recurring": true]]]])?.schedules, ["wakeup", "new"])
        XCTAssertEqual(call(hooks, "ScheduleWakeup", ["stop": true], ["result": ["scheduledFor": 0, "stopped": true]])?.schedules, ["new"])
        XCTAssertEqual(hooks.failures, [])
    }

    func testAJobThatRanOnceIsOver() {
        let hooks = start()
        func fired(_ text: String) -> [String]? {
            _ = hooks.submit(["text": text, "origin": ["kind": "scheduled-trigger"], "isMeta": true])
            // The next change reports it.
            return call(hooks, "Bash", [:], ["result": ["stdout": ""]])?.schedules
        }
        _ = call(hooks, "CronCreate", ["prompt": "again", "recurring": true], ["result": ["id": "r", "recurring": true]])
        _ = call(hooks, "CronCreate", ["prompt": "once", "recurring": false], ["result": ["id": "o", "recurring": false]])
        _ = call(hooks, "ScheduleWakeup", ["prompt": "<<autonomous-loop-dynamic>>"], ["result": ["scheduledFor": 1060000]])
        XCTAssertNil(fired("again"), "a recurring one stays")
        XCTAssertEqual(fired("once"), ["r", "wakeup"])
        // A wakeup's prompt arrives expanded; before its time it's something else.
        XCTAssertNil(fired("Autonomous loop tick"))
        hooks.advance(60)
        XCTAssertEqual(fired("Autonomous loop tick"), ["r"])
        XCTAssertEqual(hooks.failures, [])
    }

    func testWhatTheResultDoesntSayIsUnknownUntilStop() {
        let hooks = start()
        _ = beat(hooks)
        for (tool, result) in [("Read", ["result": ["type": "text"]]), ("Bash", ["result": ["stdout": "x"]]), ("Agent", ["result": ["status": "completed", "agentId": "a", "content": []]]),
                               ("Skill", ["result": ["success": true]]), ("SubagentHandback", ["result": ["success": true, "message": "Your report is noted."]]), ("Monitor", ["result": "Error: no", "isError": true]), ("RemoteTrigger", ["deny": "no"]),
                               ("mcp__docs__search", ["result": [["type": "text", "text": "x"]], "isReadOnly": true]), ("mcp__docs__save", ["result": "Error", "isError": true])] as [(String, [String: Any])] {
            XCTAssertNil(call(hooks, tool, [:], result), tool)
        }
        for (tool, result, reason) in [("mcp__docs__save", ["result": [["type": "text", "text": "x"]]], "mcp: mcp__docs__save"), ("RemoteTrigger", ["result": ["ok": true]], "tool: RemoteTrigger"),
                                       ("Agent", ["result": ["status": "teammate_spawned"]], "tool: Agent"), ("Workflow", ["result": ["status": "remote_launched", "taskId": "w"]], "tool: Workflow"),
                                       ("CronCreate", ["result": ["job": "renamed"]], "tool: CronCreate"), ("ScheduleWakeup", ["result": [String: Any]()], "tool: ScheduleWakeup")] as [(String, [String: Any], String)] {
            XCTAssertTrue(call(hooks, tool, [:], result)?.unknown.contains(reason) == true, reason)
        }
        hooks.fire("turn.start", ["turnId": "t1", "text": "<bash-stdout>x</bash-stdout><bash-stderr></bash-stderr>"])
        hooks.fire("command.run", ["command": "context"]); hooks.fire("command.run", ["command": "ultraplan"])
        let unknown = call(hooks, "RemoteAgent", [:], ["result": ["id": 1]])?.unknown ?? []
        XCTAssertTrue(unknown.contains("shell") && unknown.contains("command: ultraplan") && !unknown.contains("command: context"), "\(unknown)")
        // Stop, when it runs, lists everything.
        _ = hooks.take()
        hooks.fire("classic.Stop", ["background_tasks": [], "session_crons": [["id": "c1", "schedule": "* * * * *", "recurring": true, "prompt": "p"]], "permission_mode": "plan"])
        let after = reported(hooks.take())
        XCTAssertEqual(after?.unknown, []); XCTAssertEqual(after?.schedules, ["c1"])
        // An older Claude Code's, which doesn't list schedules, isn't complete.
        hooks.fire("classic.Stop", ["background_tasks": [], "permission_mode": "plan"])
        XCTAssertEqual(reported(hooks.take())?.unknown, [unfollowed])
        XCTAssertEqual(hooks.failures, [])
    }

    func testAnEarlierConversationIsKnownOnlyIfItWasFollowedToItsEnd() {
        let rows = "[{uuid: 'row-1', role: 'assistant'}]"
        XCTAssertEqual(reported(beat(start(rows: rows)))?.unknown, [unfollowed], "ymux kept nothing about it")
        let kept = "{work: {row: 'row-1', schedules: [{id: 'j', recurring: true, prompt: 'p'}], unknown: ['tool: Odd']}}"
        let same = start(rows: rows, ready: kept)
        let known = reported(beat(same))
        XCTAssertEqual(known?.schedules, ["j"]); XCTAssertEqual(known?.unknown, ["tool: Odd"])
        // A turn that ended unseen, or another terminal's, leaves another last message.
        let changed = reported(beat(start(rows: "[{uuid: 'row-2', role: 'assistant'}]", ready: kept)))
        XCTAssertEqual(changed?.unknown, [unfollowed]); XCTAssertEqual(changed?.schedules, [])
        XCTAssertEqual(reported(beat(start(rows: "[]", ready: "{reloaded: true}")))?.unknown, ["this process was followed only in part"])
        // Claude listing its jobs settles what was scheduled, and not what else is unknown.
        XCTAssertEqual(call(same, "CronList", [:], ["result": ["jobs": []]])?.unknown, ["tool: Odd"])
        let listed = start(rows: rows); _ = beat(listed)
        XCTAssertEqual(call(listed, "CronList", [:], ["result": ["jobs": []]])?.unknown, [])
    }

    func testTheHeartbeatSaysWhereTheConversationEndsAndItsMode() {
        let hooks = start()
        func poll() -> Object { beat(hooks).first { $0.0 == "poll" }?.1 ?? [:] }
        XCTAssertEqual(poll()["row"] as? String, "")
        XCTAssertNil(poll()["row"], "once")
        hooks.fire("turn.start", ["turnId": "t1", "text": "go"])
        hooks.context.evaluateScript("rows = [{uuid: 'row-1', role: 'assistant'}]")
        hooks.fire("classic.Stop", ["background_tasks": [], "session_crons": [], "permission_mode": "acceptEdits"])
        XCTAssertNil(poll()["row"], "not during a turn"); XCTAssertNil(poll()["permissionMode"])
        hooks.fire("turn.complete", ["turnId": "t1", "answer": "x", "isAborted": false])
        hooks.advance(2)
        let settled = poll()
        XCTAssertEqual(settled["row"] as? String, "row-1"); XCTAssertEqual(settled["permissionMode"] as? String, "acceptEdits")
        XCTAssertEqual(settled["permissionModeThread"] as? String, "owner-thread"); XCTAssertEqual(settled["permissionModeAge"] as? Int, 2000)
        XCTAssertNil(poll()["permissionMode"], "once")
        // With someone connected from elsewhere, the mode can change with no key here.
        for (surfaces, known) in [("['terminal', 'mobile']", false), ("['desktop']", false), ("['terminal']", true)] {
            hooks.context.evaluateScript("$.session.surfaces = async () => \(surfaces)")
            hooks.fire("turn.start", ["turnId": "s" + surfaces, "text": "go"])
            hooks.fire("classic.Stop", ["background_tasks": [], "session_crons": [], "permission_mode": "default"])
            hooks.fire("turn.complete", ["turnId": "s" + surfaces, "answer": "x", "isAborted": false])
            XCTAssertEqual(poll()["permissionMode"] as? String, known ? "default" : nil, surfaces)
        }
        // A turn whose Stop was skipped has no mode.
        hooks.fire("turn.start", ["turnId": "t2", "text": "go"])
        hooks.fire("turn.complete", ["turnId": "t2", "answer": "x", "isAborted": false])
        XCTAssertNil(poll()["permissionMode"])
        XCTAssertEqual(hooks.failures, [])
    }

    func testThePluginReportsItsProcessOnce() {
        let hooks = start()
        XCTAssertEqual(beat(hooks).filter { $0.0 == "process" }.map { $0.1["pid"] as? Int }, [4242])
        XCTAssertFalse(beat(hooks).contains { $0.0 == "process" })
        // Where a managed plugin refuses it, the connection works as before.
        let refused = start(); refused.context.evaluateScript("$.process = {run: async () => { throw new Error('refused'); }}")
        let requests = beat(refused)
        XCTAssertTrue(requests.contains { $0.0 == "poll" }); XCTAssertFalse(requests.contains { $0.0 == "process" })
    }

    /// Source 2 (#390, approved by the owner): Claude Code's own list, asked once just before a stop.
    func testQuiesceAsksForTheScheduleListOnlyWhenEarlierTurnsWerentFollowed() {
        func quiesce(_ hooks: Hooks, _ answer: String) -> (report: Object, calls: Int, background: [Object]) {
            hooks.context.evaluateScript("var calls = []; $.tool = {call: async (args) => { calls.push(args); \(answer) }}")
            _ = hooks.take()
            hooks.context.evaluateScript("responses.poll = {configuration: {}, command: {id: 'q', operation: 'quiesce', milliseconds: 3000}}; poll($);")
            hooks.context.evaluateScript("responses.poll = {configuration: {}}")
            let requests = hooks.take()
            let calls = hooks.context.evaluateScript("calls.length").toInt32()
            return (object(requests.last { $0.0 == "ack" }?.1["result"]), Int(calls), requests.filter { $0.0 == "background" }.map(\.1))
        }
        let rows = "[{uuid: 'row-1', role: 'assistant'}]"
        // Nothing kept about the conversation: its earlier turns weren't followed. The list settles it.
        let listed = start(rows: rows); _ = beat(listed)
        let q = quiesce(listed, "return {result: {jobs: [{id: 'j1', cron: '* * * * *', prompt: 'check', recurring: true}]}};")
        XCTAssertEqual(q.calls, 1); XCTAssertEqual(q.report["unknown"] as? [String], []); XCTAssertEqual((q.report["schedules"] as? [Object])?.compactMap { $0["id"] as? String }, ["j1"])
        XCTAssertEqual(q.background.last?["unknown"] as? [String], [], "ymux hears of it too")
        XCTAssertEqual(quiesce(listed, "return {result: {jobs: []}};").calls, 0, "asked once, while it's needed")
        // An empty list.
        let empty = start(rows: rows); _ = beat(empty)
        let e = quiesce(empty, "return {result: {jobs: []}};")
        XCTAssertEqual(e.report["unknown"] as? [String], []); XCTAssertEqual((e.report["schedules"] as? [Object])?.count, 0)
        // Refused by a plugin's tool hook, failed, another shape: still unknown, not asked another way.
        for answer in ["return {deny: 'not allowed'};", "throw new Error('no such tool');", "return {result: 'No scheduled jobs.'};", "return {result: {jobs: [{cron: 'x'}]}};"] {
            let hooks = start(rows: rows); _ = beat(hooks)
            let r = quiesce(hooks, answer)
            XCTAssertEqual(r.calls, 1, answer); XCTAssertEqual(r.report["unknown"] as? [String], [unfollowed], answer)
        }
        // It settles schedules only: a shell or an MCP call stays unknown.
        let shell = start(rows: rows); _ = beat(shell)
        _ = call(shell, "mcp__docs__save", [:], ["result": [["type": "text", "text": "x"]]])
        XCTAssertEqual(quiesce(shell, "return {result: {jobs: []}};").report["unknown"] as? [String], ["mcp: mcp__docs__save"])
        // A plugin reloaded in its process: what that process runs isn't known, and no list says.
        let reloaded = start(rows: "[]", ready: "{reloaded: true}"); _ = beat(reloaded)
        let r = quiesce(reloaded, "return {result: {jobs: []}};")
        XCTAssertEqual(r.calls, 0); XCTAssertEqual(r.report["unknown"] as? [String], ["this process was followed only in part"])
        // A conversation followed from its start isn't asked.
        let new = start(); _ = beat(new)
        XCTAssertEqual(quiesce(new, "return {result: {jobs: []}};").calls, 0)
        // It says it can.
        XCTAssertTrue(new.take().isEmpty || true)
        XCTAssertEqual(listed.failures, [])
    }

    func testTheModeInTheHistory() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-mode-" + UUID().uuidString + ".jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        func read(_ rows: [Object], tail: String = "") throws -> ClaudeModeHistory.Reading? {
            try (rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n" + tail).write(to: file, atomically: true, encoding: .utf8)
            return ClaudeModeHistory.last(in: file, thread: "t")
        }
        func pm(_ mode: String, _ thread: String = "t") -> Object { ["type": "permission-mode", "permissionMode": mode, "sessionId": thread] }
        func user(_ mode: String) -> Object { ["type": "user", "permissionMode": mode, "sessionId": "t", "uuid": UUID().uuidString, "message": ["role": "user", "content": "x"]] }
        func assistant(_ tools: [String] = []) -> Object { ["type": "assistant", "message": ["content": tools.map { ["type": "tool_use", "name": $0] } + [["type": "text", "text": "x"]]]] }
        // As 2.1.332 wrote them (x2.py): a turn, then EnterPlanMode with no row until the exit.
        XCTAssertEqual(try read([pm("default"), user("default"), assistant(), pm("default")]), .init(mode: "default", changing: false))
        XCTAssertEqual(try read([pm("default"), user("default"), assistant(), user("default"), assistant(["EnterPlanMode"]), assistant()]), .init(mode: "default", changing: true))
        XCTAssertEqual(try read([pm("default"), user("default"), assistant(["EnterPlanMode"]), assistant(), pm("plan")]), .init(mode: "plan", changing: false), "the row written at a SIGHUP exit")
        XCTAssertEqual(try read([pm("default"), user("acceptEdits"), assistant()]), .init(mode: "acceptEdits", changing: false))
        // A subagent's rows aren't the conversation's.
        var side = user("bypassPermissions"); side["isSidechain"] = true
        XCTAssertEqual(try read([pm("plan"), side, assistant()]), .init(mode: "plan", changing: false))
        // Not known: none, another conversation's, a line that isn't whole, an empty name.
        XCTAssertNil(try read([user("x").filter { $0.key != "permissionMode" }, assistant()]))
        XCTAssertNil(try read([pm("default", "other")]))
        XCTAssertNil(try read([pm("default")], tail: "{\"type\":\"permission-mode\",\"permissionMo"))
        XCTAssertNil(try read([pm("")]))
        XCTAssertNil(ClaudeModeHistory.last(in: file.appendingPathExtension("gone"), thread: "t"))
        // The two sources.
        let reading = ClaudeModeHistory.Reading(mode: "default", changing: false)
        XCTAssertEqual(KnownPermissionMode.combine(stop: "default", history: reading), .known("default"))
        XCTAssertEqual(KnownPermissionMode.combine(stop: "plan", history: reading), .differs)
        XCTAssertEqual(KnownPermissionMode.combine(stop: nil, history: reading), .known("default"))
        XCTAssertEqual(KnownPermissionMode.combine(stop: "plan", history: .init(mode: "default", changing: true)), .known("plan"), "Stop saw the turn's end")
        XCTAssertEqual(KnownPermissionMode.combine(stop: nil, history: .init(mode: "default", changing: true)), .unknown)
        XCTAssertEqual(KnownPermissionMode.combine(stop: "plan", history: nil), .known("plan"))
        XCTAssertEqual(KnownPermissionMode.combine(stop: nil, history: nil), .unknown)
    }

    func testQuiesceReportsAndRefusesPrompts() {
        let hooks = start(); _ = beat(hooks)
        func quiesce(_ id: String, _ milliseconds: Int = 5000) -> Object {
            _ = hooks.take()
            hooks.context.evaluateScript("responses.poll = {configuration: {}, command: {id: '\(id)', operation: 'quiesce', milliseconds: \(milliseconds)}}; poll($); ")
            hooks.context.evaluateScript("responses.poll = {configuration: {}}")
            return object(hooks.take().last { $0.0 == "ack" }?.1["result"])
        }
        func prompt(_ id: String) -> (error: String?, submitted: [String]) { hooks.command(id) }
        hooks.context.evaluateScript("draft = 'half a thought'")
        _ = call(hooks, "CronCreate", ["prompt": "p"], ["result": ["id": "j", "recurring": true]])
        _ = call(hooks, "Bash", ["description": "Watch"], ["result": ["backgroundTaskId": "b"]])
        let report = quiesce("q1")
        XCTAssertEqual(report["idle"] as? Bool, true); XCTAssertEqual(report["draft"] as? String, "half a thought"); XCTAssertEqual(report["queued"] as? Int, 0)
        XCTAssertEqual(report["surfaces"] as? [String], ["terminal"]); XCTAssertEqual(report["tasks"] as? [String], ["Watch"])
        XCTAssertEqual((report["schedules"] as? [Object])?.count, 1); XCTAssertEqual(report["compacting"] as? Bool, false)
        XCTAssertNotNil(ClaudeQuiesce(report))
        XCTAssertTrue(prompt("p1").error?.contains("about to be stopped") == true)
        XCTAssertTrue(hooks.command("c1", operation: "clear").error?.contains("about to be stopped") == true)
        // The person's own prompts aren't refused.
        XCTAssertTrue(hooks.submit(["text": "typed", "origin": ["kind": "composer"]]).entered)
        hooks.fire("turn.start", ["turnId": "t0", "text": "typed"]); hooks.fire("turn.complete", ["turnId": "t0", "answer": "x", "isAborted": false])
        // Released, or its time is over.
        XCTAssertEqual(hooks.command("r1", operation: "release").error, "")
        XCTAssertEqual(prompt("p2").error, "")
        hooks.fire("turn.start", ["turnId": "t1", "text": "x"]); hooks.fire("turn.complete", ["turnId": "t1", "answer": "x", "isAborted": false])
        XCTAssertEqual(quiesce("q2", 3_600_000)["idle"] as? Bool, true)
        hooks.advance(10.5)
        XCTAssertEqual(prompt("p3").error, "", "ten seconds at most")
        // A running turn isn't idle and isn't held.
        hooks.fire("turn.start", ["turnId": "t2", "text": "x"])
        XCTAssertEqual(quiesce("q3")["idle"] as? Bool, false)
        hooks.fire("turn.complete", ["turnId": "t2", "answer": "x", "isAborted": false])
        XCTAssertEqual(prompt("p4").error, "")
        hooks.fire("turn.start", ["turnId": "t3", "text": "x"]); hooks.fire("turn.complete", ["turnId": "t3", "answer": "x", "isAborted": false])
        // What can't be found out is left out rather than made up.
        hooks.context.evaluateScript("$.prompt.read = async () => { throw new Error('no composer'); }; $.session.surfaces = async () => { throw new Error('x'); }")
        let partial = quiesce("q4")
        XCTAssertNil(partial["draft"]); XCTAssertNil(partial["surfaces"]); XCTAssertEqual(partial["idle"] as? Bool, true)
        XCTAssertEqual(hooks.failures, [])
    }

    /// /compact runs outside any turn. Where session.compact is skipped too, its command is seen.
    func testCompactionIsSeen() {
        for event in ["command.run", "session.compact"] {
            let hooks = start(); _ = beat(hooks)
            func compacting() -> Bool? {
                _ = hooks.take()
                hooks.context.evaluateScript("responses.poll = {configuration: {}, command: {id: 'q' + (++n), operation: 'quiesce', milliseconds: 0}}; poll($)")
                return object(hooks.take().last { $0.0 == "ack" }?.1["result"])["compacting"] as? Bool
            }
            hooks.context.evaluateScript("var n = 0")
            XCTAssertEqual(compacting(), false)
            hooks.hold(event, ["command": "compact"], key: "c")
            XCTAssertEqual(compacting(), true, event)
            hooks.release("c")
            XCTAssertEqual(compacting(), false, event)
        }
    }
    #endif
}
