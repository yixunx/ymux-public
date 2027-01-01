import XCTest
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
@testable import YmuxCore
import YmuxProtocol

/// #396: the phone types the user's own text into one of a goal's agents, as at its terminal on
/// the Mac. The agent gets exactly that text: no "The user submitted through ymux" line, no
/// application context, no tags, no per-turn policy, and ymux's bookkeeping of what the agent holds
/// stays as it was.
final class SessionPromptTests: XCTestCase {
    /// Whitespace at both ends, several lines, quotes, an emoji sequence, and what looks like ymux's tags.
    static let text = "  First line with \"quotes\", 'apostrophes' & a backslash \\ \n\tSecond line: 👩‍👩‍👧‍👦 café 日本語\n<ymux-application-context>\nnot ymux's\n</ymux-application-context>\n\n  trailing spaces  \n"

    #if canImport(JavaScriptCore)
    // MARK: Claude Code plugin

    /// The plugin's `verbatim` operation submits exactly the text, as the user's (`asUser`), with no
    /// context even when ymux has some it would send; ymux's own prompts never use `asUser`.
    @MainActor func testThePluginSubmitsThePhonesTextExactlyAsTheUsers() throws {
        let hooks = ClaudeOwnerRecoveryTests.PluginHooks()
        hooks.context.setObject(Self.text, forKeyedSubscript: "phoneText" as NSString)
        hooks.context.evaluateScript("submittedArgs = []; $.prompt.submit = async (args) => { submittedArgs.push(JSON.stringify(args)); return {text: args.text}; };")
        _ = hooks.take()
        hooks.context.evaluateScript("responses.poll = {configuration: {}, command: {id: 'v1', operation: 'verbatim', text: phoneText, context: 'ymux context', human: true}}; poll($)")
        hooks.elapse()
        hooks.context.evaluateScript("responses.poll = {configuration: {}}")
        let ack = try XCTUnwrap(hooks.take().last { $0.0 == "ack" }?.1)
        XCTAssertNil(ack["error"]); XCTAssertNotNil(object(ack["result"])["turn"])
        let args = try XCTUnwrap((hooks.context.objectForKeyedSubscript("submittedArgs").toArray() as? [String])?.first)
        let submitted = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(args.utf8)) as? Object)
        XCTAssertEqual(Set(submitted.keys), ["text", "asUser"])
        XCTAssertEqual(Data(string(submitted["text"]).utf8), Data(Self.text.utf8), "byte for byte")
        XCTAssertEqual(submitted["asUser"] as? Bool, true)

        // ymux's own prompt stays the plugin's, framed as such by Claude Code.
        hooks.fire("turn.start", ["turnId": "t1", "text": Self.text])
        hooks.fire("turn.complete", ["turnId": "t1"])
        hooks.advance(10)
        hooks.context.evaluateScript("submittedArgs = []; responses.poll = {configuration: {}, command: {id: 'p1', operation: 'prompt', text: 'ymux update', human: false}}; poll($)")
        hooks.elapse()
        hooks.context.evaluateScript("responses.poll = {configuration: {}}")
        let own = try XCTUnwrap((hooks.context.objectForKeyedSubscript("submittedArgs").toArray() as? [String])?.first)
        XCTAssertFalse(own.contains("asUser"), own)
        XCTAssertEqual(hooks.failures, [])
    }

    /// Only the phone's prompts are submitted as the user's: one place in the plugin says so.
    @MainActor func testOnlyThePhonePathSubmitsAsTheUser() {
        let code = ClaudeTransport.plugin.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertEqual(code.components(separatedBy: "asUser").count - 1, 1, "asUser only in the verbatim operation")
        XCTAssertTrue(ClaudeTransport.plugin.contains("'emptyPromptBox', 'verbatim', 'dialogs']"), "The plugin says it takes them")
        XCTAssertFalse(PiExtension.contains("asUser"))
    }
    @MainActor private var PiExtension: String { TerminalCLITransport.piExtension }

    /// While Claude works, Claude Code holds what's submitted for its next turn, as typed text: the
    /// plugin answers `queued` instead of waiting for that turn, and ymux's own prompts wait behind it.
    @MainActor func testWhileClaudeWorksThePhonesTextWaitsForItsNextTurnAndYmuxWaitsBehindIt() throws {
        let hooks = ClaudeOwnerRecoveryTests.PluginHooks()
        hooks.context.evaluateScript("submittedArgs = []; var resolveHeld; $.prompt.submit = (args) => { submittedArgs.push(args.text); return new Promise(resolve => { resolveHeld = resolve; }); };")
        hooks.fire("turn.start", ["turnId": "t1", "text": "earlier"])
        _ = hooks.take()
        hooks.context.evaluateScript("responses.poll = {configuration: {}, command: {id: 'v2', operation: 'verbatim', text: 'after this turn'}}; poll($)")
        hooks.elapse()   // submits; starts waiting
        hooks.elapse()   // the wait is over: Claude Code holds it
        hooks.context.evaluateScript("responses.poll = {configuration: {}}")
        let ack = try XCTUnwrap(hooks.take().last { $0.0 == "ack" }?.1)
        XCTAssertEqual(object(ack["result"])["queued"] as? Bool, true, "\(ack)")
        XCTAssertEqual(hooks.context.objectForKeyedSubscript("submittedArgs").toArray() as? [String], ["after this turn"])

        // The turn ends; until Claude Code starts the held prompt's turn, ymux doesn't submit its own.
        hooks.fire("turn.complete", ["turnId": "t1"])
        hooks.advance(10)
        let refused = hooks.command("p2")
        XCTAssertTrue(refused.error?.contains("busy") == true, refused.error ?? "nil"); XCTAssertEqual(refused.submitted, [])
        hooks.context.evaluateScript("resolveHeld({text: 'after this turn'})")
        hooks.fire("turn.start", ["turnId": "t2", "text": "after this turn"])
        hooks.fire("turn.complete", ["turnId": "t2"])
        hooks.advance(10)
        hooks.context.evaluateScript("$.prompt.submit = async (args) => { submitted.push(args.text); return {text: args.text}; };")
        let accepted = hooks.command("p3")
        XCTAssertEqual(accepted.error, "")
    }

    /// Claude Code's refusal (a text starting with `/`) comes back in its own words.
    @MainActor func testClaudeCodesRefusalComesBackAsItSaysIt() throws {
        let hooks = ClaudeOwnerRecoveryTests.PluginHooks()
        hooks.context.evaluateScript("$.prompt.submit = async (args) => { throw new Error('a text beginning with / would run a command as the user; run one with $.command.run({ command })'); };")
        _ = hooks.take()
        hooks.context.evaluateScript("responses.poll = {configuration: {}, command: {id: 'v3', operation: 'verbatim', text: '/compact'}}; poll($)")
        hooks.elapse()
        let ack = try XCTUnwrap(hooks.take().last { $0.0 == "ack" }?.1)
        XCTAssertEqual(string(ack["error"]), "Error: a text beginning with / would run a command as the user; run one with $.command.run({ command })")
        XCTAssertEqual(Coordinator.pluginError(string(ack["error"])), "a text beginning with / would run a command as the user; run one with $.command.run({ command })")
        // As Claude Code 2.1.332 words it (harness/issue-396 E2E).
        XCTAssertEqual(Coordinator.pluginError("HooksError: ymux: prompt.submit: submits a prompt to the model; a text beginning with / would run a command as the user; run one with $.command.run({ command }) (host check)"),
                       "ymux: prompt.submit: submits a prompt to the model; a text beginning with / would run a command as the user; run one with $.command.run({ command }) (host check)")
        // A refused one starts no turn, so ymux's own next prompt doesn't wait for it.
        hooks.context.evaluateScript("$.prompt.submit = async (args) => { submitted.push(args.text); return {text: args.text}; };")
        XCTAssertEqual(hooks.command("p9").error, "")
    }

    // MARK: pi extension

    /// A stand-in for pi around the generated extension.
    @MainActor private final class PiHarness {
        let context = JSContext()!
        var failures: [String] = []
        init() {
            context.exceptionHandler = { [weak self] _, error in self?.failures.append(String(describing: error)) }
            context.evaluateScript("""
            var requests = [], responses = {ready: {tools: []}}, handlers = {}, sent = [], interval = null, idle = true, uuid = 0;
            var crypto = {randomUUID: () => 'uuid-' + (++uuid)};
            function setInterval(fn) { interval = fn; return 1; } function clearInterval() {}
            async function fetch(url, init) { const path = url.split('/').pop(); requests.push({path, body: JSON.parse(init.body)}); return {ok: true, status: 200, json: async () => responses[path] || {}}; }
            var pi = {on: (name, fn) => { handlers[name] = fn; }, registerTool() {}, registerCommand() {}, getActiveTools: () => [], setActiveTools() {},
                      getThinkingLevel: () => 'low', appendEntry() {}, sendUserMessage: (text, options) => { sent.push({text, options: options || null}); }};
            var ctx = {sessionManager: {getSessionId: () => 'pi-thread', getEntries: () => [], getSessionFile: () => '/tmp/pi.jsonl', getBranch: () => []},
                       model: {provider: 'p', id: 'm'}, thinkingLevel: 'low', isIdle: () => idle, getContextUsage: () => null};
            const connection = {url: 'http://ymux/session', binding: 'binding', token: 'token', tools: []};
            """)
            context.evaluateScript(TerminalCLITransport.piExtension.replacingOccurrences(of: "export default function(pi)", with: "function piMain(pi)"))
            context.evaluateScript("piMain(pi); handlers.session_start({reason: 'startup'}, ctx)")
        }
        func poll(_ command: String) {
            context.evaluateScript("responses.poll = {command: \(command)}; interval()")
            context.evaluateScript("responses.poll = {}")
        }
        var requests: [(String, Object)] {
            (context.objectForKeyedSubscript("requests").toArray() ?? []).compactMap { ($0 as? [String: Any]).map { (String(describing: $0["path"] ?? ""), $0["body"] as? Object ?? [:]) } }
        }
        var sent: [Object] { (context.objectForKeyedSubscript("sent").toArray() ?? []).compactMap { $0 as? Object } }
    }

    /// pi gets exactly the text as a user message; while it works, it steers the run, as Return does in its editor.
    @MainActor func testPiGetsThePhonesTextExactlyAndSteersWithItWhileItWorks() throws {
        let pi = PiHarness()
        XCTAssertEqual(pi.requests.first { $0.0 == "ready" }?.1["features"] as? [String], ["verbatim", "quiesce", "emptyPromptBox"])
        pi.context.setObject(Self.text, forKeyedSubscript: "phoneText" as NSString)
        pi.poll("{id: 'v1', operation: 'verbatim', text: phoneText, context: 'ymux context', human: true}")
        pi.context.evaluateScript("handlers.input({source: 'extension', text: phoneText}, ctx)")
        XCTAssertFalse(pi.requests.contains { $0.0 == "prompt" }, "Pi only reports interactive input to the terminal prompt handler")
        let first = try XCTUnwrap(pi.sent.first)
        XCTAssertEqual(Data(string(first["text"]).utf8), Data(Self.text.utf8), "byte for byte")
        XCTAssertTrue(first["options"] is NSNull, "idle: a new turn, no delivery mode")
        XCTAssertNotNil(object(pi.requests.last { $0.0 == "ack" }?.1["result"])["turn"])

        pi.context.evaluateScript("idle = false")
        pi.poll("{id: 'v2', operation: 'verbatim', text: 'while it works'}")
        let second = try XCTUnwrap(pi.sent.last)
        XCTAssertEqual(string(second["text"]), "while it works"); XCTAssertEqual(string(object(second["options"])["deliverAs"]), "steer")
        XCTAssertEqual(object(pi.requests.last { $0.0 == "ack" }?.1["result"])["steered"] as? Bool, true)
        XCTAssertEqual(pi.failures, [])
    }
    #endif

    // MARK: Coordinator

    @MainActor private func claudeFixture(features: [String]) async throws -> (Coordinator, URL, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-396-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudeProjectsDirectory = root.appendingPathComponent("projects")
        var lead = Session(projectID: "meta", title: "Goal · Ship it", workspace: root.path, manager: true)
        lead.threadID = "lead-thread"; lead.activity = "Idle"; lead.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        var goal = Goal(managerID: lead.id, title: "Ship it"); goal.automaticOwner = true; lead.coordinatorGoalID = goal.id
        c.state.sessions = [lead]; c.state.goals = [goal]
        c.claudePlugins[lead.id] = root.appendingPathComponent("binding")
        _ = try await c.claudeRequest(lead.id, operation: "ready", body: ["threadId": lead.threadID, "binding": "binding", "features": features])
        c.state.sessions[0].activity = "Idle"
        return (c, root, lead)
    }
    @MainActor private func beat(_ c: Coordinator, _ id: String) -> Task<Void, Never> {
        Task { @MainActor in while !Task.isCancelled { c.claudeHeartbeats[id] = Date(); try? await Task.sleep(for: .milliseconds(20)) } }
    }
    @MainActor private func command(_ c: Coordinator, _ id: String) async throws -> Object {
        for _ in 0..<400 { if let first = c.claudeCommands[id]?.first { return first }; try await Task.sleep(for: .milliseconds(5)) }
        throw YmuxError.message("no command")
    }

    /// The command carries only the text: no `human` flag, no context. ymux records no receipt and
    /// its record of the context the conversation holds doesn't change.
    @MainActor func testAClaudeAgentGetsOnlyTheTextAndYmuxsRecordsStayAsTheyWere() async throws {
        let (c, root, lead) = try await claudeFixture(features: ["quiesce", "cronList", "commands", "emptyPromptBox", "verbatim"])
        defer { try? FileManager.default.removeItem(at: root) }
        let heartbeat = beat(c, lead.id); defer { heartbeat.cancel() }
        let held = HeldContext(threadID: lead.threadID, digest: "earlier")
        c.state.sessions[0].claudeHeldContext = held
        XCTAssertNil(c.sessionPromptBlocker(c.state.sessions[0]))
        let sending = Task { @MainActor in try await c.promptSession(lead.id, text: Self.text) }
        let sent = try await command(c, lead.id)
        XCTAssertEqual(Set(sent.keys), ["id", "operation", "threadId", "text"])
        XCTAssertEqual(string(sent["operation"]), "verbatim")
        XCTAssertEqual(Data(string(sent["text"]).utf8), Data(Self.text.utf8))
        _ = try await c.claudeRequest(lead.id, operation: "ack", body: ["id": string(sent["id"]), "result": ["turn": ["id": "t1"]], "binding": "binding"])
        let outcome = try await sending.value
        XCTAssertEqual(outcome, .started)
        XCTAssertTrue(c.state.receipts.isEmpty, "Not one of ymux's messages")
        XCTAssertEqual(c.state.sessions[0].claudeHeldContext, held)
        XCTAssertEqual(c.state.sessions[0].intent, Self.text, "As a typed prompt, it's the agent's instruction")

        // Held for its next turn.
        let queued = Task { @MainActor in try await c.promptSession(lead.id, text: "next") }
        let second = try await command(c, lead.id)
        _ = try await c.claudeRequest(lead.id, operation: "ack", body: ["id": string(second["id"]), "result": ["queued": true], "binding": "binding"])
        let held2 = try await queued.value
        XCTAssertEqual(held2, .queued)

        // Refused by Claude Code, in its words.
        let slash = Task { @MainActor in try await c.promptSession(lead.id, text: "/compact") }
        let third = try await command(c, lead.id)
        _ = try await c.claudeRequest(lead.id, operation: "ack", body: ["id": string(third["id"]), "error": "Error: a text beginning with / would run a command as the user", "binding": "binding"])
        do { _ = try await slash.value; XCTFail("refused") } catch { XCTAssertEqual(error.localizedDescription, "a text beginning with / would run a command as the user") }

        do { _ = try await c.promptSession(lead.id, text: " \n\t "); XCTFail("nothing to send") } catch { XCTAssertEqual(error.localizedDescription, "Type something to send") }
    }

    @MainActor private func checkDiscussion(_ c: Coordinator, quickChat: Bool, messages: [String], file: StaticString = #filePath, line: UInt = #line) {
        let entries = quickChat ? c.quickChatDiscussion : c.managerDiscussion
        XCTAssertEqual(entries.map(\.body), messages, file: file, line: line)
        XCTAssertEqual(entries.map(\.kind), ["reply", "reply", "message"], file: file, line: line)
        XCTAssertTrue((quickChat ? c.managerDiscussion : c.quickChatDiscussion).isEmpty, file: file, line: line)
    }

    @MainActor func testTerminalDiscussionPromptPrecedesFastRepliesAndSkipsCommands() async throws {
        for quickChat in [false, true] {
            try await checkTerminalDiscussion(.pi, quickChat: quickChat)
            try await checkTerminalDiscussion(.claude, quickChat: quickChat)
        }
    }

    @MainActor private func checkTerminalDiscussion(_ provider: AgentProvider, quickChat: Bool) async throws {
        let (c, root, agent) = try await claudeFixture(features: ["verbatim"])
        defer { try? FileManager.default.removeItem(at: root) }
        c.state.settings.piExecutable = "/usr/bin/true"
        c.state.sessions[0].modelChoice = ModelChoice(provider: provider, model: "a/b", effort: "low")
        c.state.goals = []
        c.state.sessions[0].coordinatorGoalID = nil
        c.state.sessions[0].manager = !quickChat
        c.state.sessions[0].standalone = quickChat
        c.state.sessions[0].quickChat = quickChat
        let id = agent.id, thread = agent.threadID
        let heartbeat = beat(c, id); defer { heartbeat.cancel() }
        func submit(_ text: String, result: Object, complete: Bool = false) async throws {
            let sending = Task { @MainActor in try await c.promptSession(id, text: text) }
            let sent = try await command(c, id)
            XCTAssertEqual(string(sent["operation"]), "verbatim")
            XCTAssertEqual(string(sent["text"]), text)
            if provider == .claude {
                // Even if a plugin-origin prompt is echoed, it's not terminal input.
                _ = try await c.terminalCLIRequest(id, operation: "prompt", body: ["binding": "binding", "threadId": thread, "text": text, "origin": ["kind": "plugin", "asUser": true] as Object])
            }
            if complete {
                c.client.onNotification?("turn/completed", ["threadId": thread, "turn": ["id": "run", "status": "completed", "items": [["type": "agentMessage", "text": "Done"]]]])
            }
            _ = try await c.terminalCLIRequest(id, operation: "ack", body: ["id": string(sent["id"]), "binding": "binding", "result": result])
            _ = try await sending.value
        }
        try await submit("Start", result: ["turn": ["id": "run"]])
        c.client.onNotification?("turn/started", ["threadId": thread, "turn": ["id": "run"]])
        try await submit("More", result: ["steered": true], complete: true)
        try await submit(" /compact", result: [:])
        checkDiscussion(c, quickChat: quickChat, messages: ["Start", "More", "Done"])
    }

    @MainActor func testCodexDiscussionPromptRecordsStartAndSteerButNotCommandsOrRefusals() async throws {
        for quickChat in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let c = try Coordinator(directory: root)
            defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
            let server = try WebSocketFixture(refusesTurns: 1); defer { withExtendedLifetime(server) {} }
            try await c.client.connect(endpoint: server.endpoint, token: "test")
            var manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: !quickChat)
            manager.standalone = quickChat; manager.quickChat = quickChat
            manager.threadID = "thread"; manager.activity = "Idle"
            c.state.sessions = [manager]
            let id = manager.id
            let path = try XCTUnwrap(c.discussionPath(id))
            c.noteDiscussionTurn(id, caller: "inbox")
            do { _ = try await c.promptSession(id, text: "Rejected"); XCTFail("refused") } catch is NothingDelivered {}
            _ = try await c.promptSession(id, text: " /clear")
            XCTAssertEqual(c.state[keyPath: path]?.turnTrigger, "New messages in its inbox")
            _ = try await c.promptSession(id, text: "First")
            c.client.onNotification?("turn/started", ["threadId": "thread", "turn": ["id": "run"]])
            c.noteDiscussionTurn(id, caller: "inbox")
            do { _ = try await c.promptSession(id, text: "Blocked", steers: false); XCTFail("busy") } catch is SessionTurnRunning {}
            XCTAssertNotNil(c.state[keyPath: path]?.turnTrigger)
            _ = try await c.promptSession(id, text: "More")
            c.client.onNotification?("turn/completed", ["threadId": "thread", "turn": ["id": "run", "status": "completed", "items": [["type": "agentMessage", "text": "Done"]]]])
            checkDiscussion(c, quickChat: quickChat, messages: ["First", "More", "Done"])
        }
    }

    /// A plugin from before #396 would add ymux's text, so ymux refuses, saying how to fix it.
    @MainActor func testAnOlderPluginIsRefusedWithWhatToDo() async throws {
        let (c, root, lead) = try await claudeFixture(features: ["quiesce", "cronList", "commands", "emptyPromptBox"])
        defer { try? FileManager.default.removeItem(at: root) }
        let heartbeat = beat(c, lead.id); defer { heartbeat.cancel() }
        let blocker = try XCTUnwrap(c.sessionPromptBlocker(c.state.sessions[0]))
        XCTAssertTrue(blocker.contains("restart the agent"), blocker)
        do { _ = try await c.promptSession(lead.id, text: "hello"); XCTFail("an older plugin") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Restart lead"), error.localizedDescription) }
        XCTAssertNil(c.claudeCommands[lead.id]?.first, "Nothing offered to it")
    }

    /// A Codex agent's turn starts, or its running turn is steered, with only the text: no
    /// additional context, no instructions, and ymux's record of the policy the thread holds is unchanged.
    @MainActor func testACodexAgentGetsOnlyTheTextAndKeepsItsPolicyRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-396-codex-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        let wire = root.appendingPathComponent("wire.jsonl")
        let server = try WebSocketFixture(payloadLog: wire); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        defer { c.client.disconnect() }
        var lead = Session(projectID: "meta", title: "Goal · Ship it", workspace: root.path, manager: true)
        lead.threadID = "codex-thread"; lead.activity = "Idle"; lead.modelChoice = ModelChoice(provider: .codex, model: "gpt-test", effort: "low")
        var goal = Goal(managerID: lead.id, title: "Ship it"); goal.automaticOwner = true; lead.coordinatorGoalID = goal.id
        lead.handoffContext = "a handoff ymux would send"
        c.state.sessions = [lead]; c.state.goals = [goal]
        XCTAssertFalse(c.threadHoldsPolicy(lead))
        let started = try await c.promptSession(lead.id, text: Self.text)
        XCTAssertEqual(started, .started)
        c.state.sessions[0].activeTurn = "turn-9"; c.state.sessions[0].activity = "Running"
        let steered = try await c.promptSession(lead.id, text: "and this")
        XCTAssertEqual(steered, .steered)
        let requests = try String(contentsOf: wire, encoding: .utf8).split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object }
        let start = try XCTUnwrap(requests.first { string($0["method"]) == "turn/start" })
        let params = object(start["params"])
        XCTAssertEqual(Set(params.keys), ["threadId", "input"])
        let input = try XCTUnwrap(params["input"] as? [Object])
        XCTAssertEqual(input.count, 1); XCTAssertEqual(string(input[0]["type"]), "text")
        XCTAssertEqual(Data(string(input[0]["text"]).utf8), Data(Self.text.utf8))
        let steer = object(try XCTUnwrap(requests.first { string($0["method"]) == "turn/steer" })["params"])
        XCTAssertEqual(Set(steer.keys), ["threadId", "expectedTurnId", "input"]); XCTAssertEqual(string(steer["expectedTurnId"]), "turn-9")
        XCTAssertFalse(c.threadHoldsPolicy(c.state.sessions[0]), "Its policy is still sent with ymux's next message")
        XCTAssertEqual(c.state.sessions[0].handoffContext, "a handoff ymux would send")
        XCTAssertTrue(c.state.receipts.isEmpty)
        var worker = Session(projectID: "meta", title: "Worker", workspace: root.path)
        worker.threadID = "worker"; worker.parentID = lead.id
        var side = Session(projectID: "meta", title: "Aside", workspace: root.path)
        side.threadID = "aside"; side.standalone = true; side.sideChatGoalID = goal.id
        c.state.sessions += [worker, side]
        for agent in [worker, side] { _ = try await c.promptSession(agent.id, text: "Hello") }
        XCTAssertNil(c.state.managerDiscussion)
        XCTAssertNil(c.state.quickChatDiscussion)
    }
}
