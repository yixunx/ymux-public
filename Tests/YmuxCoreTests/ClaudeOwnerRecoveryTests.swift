import XCTest
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
@testable import YmuxCore

/// A Claude goal owner interrupted by quitting ymux continues once after restart,
/// as a Codex owner does, without any periodic reconciliation.
final class ClaudeOwnerRecoveryTests: XCTestCase {
    @MainActor private func save(_ root: URL, configure: (inout Session, inout Goal) -> Void) throws -> String {
        let c = try Coordinator(directory: root)
        var owner = Session(projectID: root.path, title: "Owner", workspace: root.path, manager: true)
        owner.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        owner.threadID = "owner-thread"; owner.intent = "Continue this goal"
        var goal = Goal(managerID: owner.id, title: "Interrupted work")
        goal.automaticOwner = true; goal.projectIDs = [root.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        goal.reviewGeneration = 1
        var event = GoalReviewEvent(reason: "Original work", generation: 1, observedRevision: 0)
        event.delivery = "delivered"; event.turnID = "owner-turn"; goal.reviewEvents = [event]
        configure(&owner, &goal)
        c.state.sessions = [owner]; c.initializeLedger(&goal); c.state.goals = [goal]
        try c.persist()
        return owner.id
    }
    /// Reopens the store as a restarted app whose relaunched terminal connects.
    @MainActor private func restart(_ root: URL) throws -> Coordinator {
        let c = try Coordinator(directory: root)
        for s in c.state.sessions { c.claudePlugins[s.id] = root.appendingPathComponent("binding") }
        c.fakeTerminals.onLaunch = { [weak c] s in
            _ = try await c?.claudeRequest(s.id, operation: "ready", body: ["binding": "binding", "threadId": s.threadID])
        }
        return c
    }
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ymux-claude-recovery-" + UUID().uuidString) }

    @MainActor func testOwnerKilledMidTurnContinuesExactlyOnceAfterRestart() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, _ in owner.activeTurn = "owner-turn"; owner.activity = "Running" }
        do {
            let c = try restart(root)
            try await c.refresh(id)
            XCTAssertEqual(c.state.sessions[0].activity, "Idle")
            XCTAssertEqual(c.state.goals![0].recoveredInterruptionTurnID, "owner-turn")
            // Whether the killed turn handled its update is unknown, so the update goes again (#406);
            // that is the continuation, and the only one.
            XCTAssertEqual(c.state.goals![0].reviewState, "pending")
            XCTAssertEqual(c.state.goals![0].reviewEvents!.first!.delivery, "pending"); XCTAssertEqual(c.state.goals![0].reviewEvents!.first!.uncertainSends, 1)
            XCTAssertEqual(c.state.goals![0].reviewGeneration, 1)
            for _ in 0..<3 { try await c.refresh(id); try c.reconcileGoals() }
            XCTAssertEqual(c.state.goals![0].reviewGeneration, 1)
        }
        let again = try restart(root)
        try await again.refresh(id)
        XCTAssertEqual(again.state.goals![0].reviewGeneration, 1, "The recovery marker survives another restart")
    }

    @MainActor func testAbortedOwnerRecoversAfterTerminalDisconnectOverwritesOutcome() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, _ in owner.activeTurn = "owner-turn"; owner.activity = "Running" }
        do {
            // The user presses Escape, then quits ymux, which closes the terminal.
            let c = try restart(root)
            _ = try await c.claudeRequest(id, operation: "event", body: ["binding": "binding", "kind": "completed", "threadId": "owner-thread", "turnId": "owner-turn", "aborted": true])
            c.claudeTerminalExited(id)
            XCTAssertNotEqual(c.state.sessions[0].lastOutcome, "interrupted")
        }
        let c = try restart(root)
        try await c.refresh(id)
        XCTAssertEqual(c.state.goals![0].recoveredInterruptionTurnID, "owner-turn")
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.goals![0].reviewGeneration, 2)
    }

    @MainActor func testCompletedOrHeldClaudeOwnerIsNotResumed() async throws {
        for variant in ["completed", "human", "snoozed"] {
            let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
            let id = try save(root) { owner, goal in
                owner.reportedTurnID = "owner-turn"
                owner.reportedTurnStatus = variant == "completed" ? "completed" : "interrupted"
                goal.reviewEvents?[0].delivery = "consumed"
                if variant == "human" { goal.workState = "human" }
                if variant == "snoozed" { goal.status = "snoozed" }
            }
            let c = try restart(root)
            try await c.refresh(id)
            XCTAssertNil(c.state.goals![0].recoveredInterruptionTurnID, variant)
            XCTAssertEqual(c.state.goals![0].reviewGeneration, 1, variant)
        }
    }

    /// A lead whose turn ended while its background subagents or shells keep
    /// running is still working, not missing a next step (#135).
    @MainActor func testBackgroundWorkKeepsIdleClaudeLeadWorking() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, _ in owner.activity = "Idle" }
        let c = try restart(root)
        XCTAssertNil(c.state.sessions[0].reviewToolRevision)
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        XCTAssertEqual(c.state.sessions[0].reviewToolRevision, Coordinator.reviewToolRevision, "a Claude connect registers this build's tools (#188 R23-8)")
        func goal() -> Goal { c.state.goals![0] }
        func lead() -> Session { c.state.sessions[0] }
        XCTAssertEqual(c.goalAttentionKind(goal()), .nextStepMissing)
        XCTAssertEqual(c.phase(of: goal()), .idle)

        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "owner-thread", "tasks": ["Review the parser", "npm test"]])
        XCTAssertNil(c.goalAttentionKind(goal()))
        XCTAssertEqual(c.phase(of: goal()), .working)
        XCTAssertEqual(c.phase(of: lead()), .running)
        XCTAssertEqual(c.sessionInfo(lead())["backgroundTasks"] as? [String], ["Review the parser", "npm test"])
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.cell(goal().id)?.summary.phase, .working)

        // A report from a conversation the session no longer follows is ignored.
        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "old-thread", "tasks": []])
        XCTAssertEqual(c.phase(of: goal()), .working)

        // Claude resumed when the work finished and ended its next turn with none left.
        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "owner-thread", "tasks": []])
        XCTAssertEqual(c.goalAttentionKind(goal()), .nextStepMissing)
        XCTAssertEqual(c.phase(of: lead()), .idle)

        // A closed terminal takes its background work with it.
        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "owner-thread", "tasks": ["npm test"]])
        c.claudeTerminalExited(id)
        XCTAssertFalse(c.goalHasRunningWork(goal()))
    }

    /// A task's end notification removes it at once: a shell the person stops
    /// in /tasks queues a notification but starts no turn, so no Stop follows
    /// to clear it, and the goal would show Working indefinitely (#253).
    @MainActor func testEndedTaskNotificationRemovesBackgroundWork() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, _ in owner.activity = "Idle" }
        let c = try restart(root)
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        func goal() -> Goal { c.state.goals![0] }
        func lead() -> Session { c.state.sessions[0] }
        func notify(_ task: String, _ status: String, kind: String = "task-notification", removed: Bool = false) async throws {
            _ = try await c.claudeRequest(id, operation: "queued", body: ["binding": "binding", "threadId": "owner-thread", "kind": kind, "removed": removed, "pending": removed ? 0 : 1, "taskId": task, "taskStatus": status])
        }
        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "owner-thread", "tasks": ["Review the parser", "sleep 300"], "taskIds": ["a1", "b2"]])
        XCTAssertEqual(c.phase(of: goal()), .working)

        // A monitor's event, an unknown task and a plain message change nothing.
        try await notify("b2", "")
        try await notify("zz", "killed")
        try await notify("", "", kind: "message")
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Review the parser", "sleep 300"])

        try await notify("b2", "killed")
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Review the parser"])
        XCTAssertEqual(c.phase(of: goal()), .working)
        try await notify("a1", "completed")
        XCTAssertNil(c.claudeBackgroundTasks[id])
        XCTAssertEqual(c.phase(of: lead()), .idle)
        XCTAssertEqual(c.goalAttentionKind(goal()), .nextStepMissing)

        // An older plugin reports no IDs: its tasks wait for the next Stop.
        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "owner-thread", "tasks": ["sleep 300"]])
        try await notify("b2", "killed")
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["sleep 300"])
        _ = try await c.claudeRequest(id, operation: "background", body: ["binding": "binding", "threadId": "owner-thread", "tasks": []])
        XCTAssertNil(c.claudeBackgroundTasks[id])
    }

    #if canImport(JavaScriptCore)
    /// The ymux Claude plugin's own hooks, run in JavaScriptCore with a fake
    /// `$` that answers every ymux request with `{}` and records it.
    @MainActor final class PluginHooks {
        let context = JSContext()!
        var failures: [String] = []
        init() {
            context.exceptionHandler = { [weak self] _, error in self?.failures.append(String(describing: error)) }
            let source = ClaudeTransport.plugin.replacingOccurrences(of: "export function register", with: "function register")
            context.evaluateScript("const connection = {url: 'http://ymux/session', token: 'token', binding: 'binding', turnEnds: '/data/turn-ends'};\n" + source)
            context.evaluateScript("""
            // Saved files; a write "fails" or stays pending ("slow") when `writing` says so.
            var files = {}, writing = '', rows = [], failing = [];
            var requests = [], hooks = {}, agents = [], held = {}, timers = [], responses = {}, submitted = [];
            var clock = 1000000; Date.now = () => clock;
            register(function (name, a, b) {
              const reg = {handler: typeof a === 'function' ? a : b, door: typeof a === 'function' ? null : a.door, catch(fn) { reg.fallback = fn; return reg; }};
              (hooks[name] = hooks[name] || []).push(reg); return reg;
            });
            var $ = {
              session: {id: async () => 'owner-thread', messages: async (args) => args && args.last ? rows.slice(-args.last) : []},
              fs: {write: (path, text) => {
                requests.push({path: 'fs.write', body: {path}});
                if (writing === 'fails') return Promise.reject(new Error('ENOSPC'));
                if (writing === 'slow') return new Promise(resolve => { held.write = () => { files[path] = text; resolve(); }; });
                files[path] = text; return Promise.resolve();
              }},
              agent: {list: async () => agents},
              http: {fetch: async (url, init) => { const path = url.split('/').pop(); requests.push({path, body: JSON.parse(init.body)}); if (failing.includes(path)) throw new Error('no answer'); if (path === 'dialog' && JSON.parse(init.body).hold) return new Promise(resolve => { held.dialog = held['dialog ' + JSON.parse(init.body).dialogId] = value => resolve({ok: true, text: JSON.stringify(value)}); }); return {ok: true, text: JSON.stringify(responses[path] || {})}; }},
              prompt: {submit: async (args) => { submitted.push(args.text); return {text: args.text}; }},
              command: {run: async (args) => { submitted.push('/' + args.command); return {}; }},
              clock: {after: (ms, fn) => { const timer = {ms, fn, cancelled: false}; timers.push(timer); return {cancel() { timer.cancelled = true; }}; }},
            };
            function fire(name, e, result, door) {
              const reg = hooks[name].find(r => (r.door || null) === (door || null));
              reg.handler($, e, async () => result).catch(error => { requests.push({path: 'hook-error', body: {error: String(error)}}); });
            }
            // A hook whose next(e) stays pending until release(key): a tool call still running.
            function hold(name, e, key) {
              const reg = hooks[name].find(r => !r.door);
              const pending = new Promise(resolve => { held[key] = resolve; });
              reg.handler($, e, () => pending).catch(error => { requests.push({path: 'hook-error', body: {error: String(error)}}); });
            }
            // A prompt as Claude Code delivers it: the hook, then its .catch. `entered` says whether it reached the model.
            var submission = null;
            function submitPrompt(e) {
              const reg = hooks['prompt.submit'][0], outcome = submission = {entered: false, drop: null};
              const next = async (passed) => { next.called = true; outcome.entered = true; return {text: passed.text}; };
              const settle = result => { if (result && result.drop) { outcome.entered = false; outcome.drop = result.drop; } };
              reg.handler($, e, next).then(settle, error => { next.error = {kind: 'throw', message: String(error)}; return Promise.resolve(reg.fallback($, e, next)).then(settle); });
            }
            // Like hold(), and keeps what the hook returns in outcomes[key].
            var outcomes = {};
            function run(name, e, key) {
              const pending = new Promise(resolve => { held[key] = resolve; });
              const next = () => { next.called = true; return pending; };
              hooks[name][0].handler($, e, next).then(result => { outcomes[key] = result; }, error => { requests.push({path: 'hook-error', body: {error: String(error)}}); });
            }
            function release(key, result) { const settle = held[key]; delete held[key]; settle(result); }
            function elapse() { const due = timers.filter(t => !t.cancelled); timers = []; due.forEach(t => t.fn()); return due.map(t => t.ms); }
            """)
        }
        /// Fires one hook; JavaScriptCore runs its promise jobs before returning.
        func fire(_ event: String, _ e: [String: Any], result: Any = [String: Any](), door: String? = nil) {
            context.objectForKeyedSubscript("fire").call(withArguments: [event, e, result, door as Any? ?? NSNull()])
        }
        /// Delivers a prompt; returns whether it reached the model, or why it was dropped.
        func submit(_ e: [String: Any]) -> (entered: Bool, drop: String?) {
            context.objectForKeyedSubscript("submitPrompt").call(withArguments: [e])
            let outcome = context.objectForKeyedSubscript("submission")
            let drop = outcome?.objectForKeyedSubscript("drop")
            return (outcome?.objectForKeyedSubscript("entered").toBool() ?? false, drop?.isString == true ? drop?.toString() : nil)
        }
        func setAgents(_ agents: [[String: Any]]) { context.setObject(agents, forKeyedSubscript: "agents" as NSString) }
        /// Starts a hook whose call beneath stays pending until `release(key)`.
        func hold(_ event: String, _ e: [String: Any], key: String) {
            context.objectForKeyedSubscript("hold").call(withArguments: [event, e, key])
        }
        func release(_ key: String, result: Any = ["result": "done"]) {
            context.objectForKeyedSubscript("release").call(withArguments: [key, result])
        }
        /// Starts a hook as `hold` does; `outcome(key)` is what it returned, once it has.
        func run(_ event: String, _ e: [String: Any], key: String) { context.objectForKeyedSubscript("run").call(withArguments: [event, e, key]) }
        func outcome(_ key: String) -> Object? { context.objectForKeyedSubscript("outcomes")?.objectForKeyedSubscript(key)?.toDictionary() as? Object }
        /// Runs every `$.clock.after` timer that wasn't cancelled; returns their delays.
        @discardableResult func elapse() -> [Int] {
            (context.objectForKeyedSubscript("elapse").call(withArguments: []).toArray() ?? []).compactMap { ($0 as? NSNumber)?.intValue }
        }
        /// Moves the plugin's clock forward.
        func advance(_ seconds: Double) { context.evaluateScript("clock += \(seconds * 1000)") }
        /// One heartbeat that finds this command queued; returns its acknowledgement's
        /// error ("" for a success) and what the plugin submitted to Claude Code.
        func command(_ id: String, operation: String = "prompt") -> (error: String?, submitted: [String]) {
            _ = take()
            context.evaluateScript("submitted = []; responses.poll = {configuration: {}, command: {id: '\(id)', operation: '\(operation)', text: 'review \(id)'}}; poll($)")
            elapse()
            context.evaluateScript("responses.poll = {configuration: {}}")
            let ack = take().last { $0.0 == "ack" }?.1
            return (ack.map { string($0["error"]) }, (context.objectForKeyedSubscript("submitted").toArray() ?? []).map { String(describing: $0) })
        }
        /// Requests since the last call, as (operation, body).
        func take() -> [(String, Object)] {
            let list = context.objectForKeyedSubscript("requests").toArray() ?? []
            context.evaluateScript("requests = []")
            return list.compactMap { item in (item as? [String: Any]).map { (String(describing: $0["path"] ?? ""), $0["body"] as? Object ?? [:]) } }
        }
    }

    /// Background work reaches ymux from tool results and task notifications
    /// when a managed plugin sends `classic.Stop` past ymux's hooks, so its
    /// Stop report never arrives (#272).
    @MainActor func testBackgroundWorkIsTrackedWithoutStop() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, _ in owner.activity = "Idle" }
        let c = try restart(root)
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        func goal() -> Goal { c.state.goals![0] }
        func lead() -> Session { c.state.sessions[0] }
        let hooks = PluginHooks()
        /// Sends the plugin's background and queue reports to ymux, as its HTTP requests would.
        func deliver() async throws -> [Object] {
            var backgrounds: [Object] = []
            for (operation, body) in hooks.take() where ["background", "queued", "hook-skipped", "hook-error"].contains(operation) {
                XCTAssertNotEqual(operation, "hook-error", "\(body)")
                if operation == "background" { backgrounds.append(body) }
                _ = try await c.claudeRequest(id, operation: operation, body: body)
            }
            return backgrounds
        }
        func notification(_ task: String, _ status: String?) -> [String: Any] {
            ["door": "queue", "message": ["role": "user", "content": [["type": "text", "text": "<task-notification>\n<task-id>\(task)</task-id>\n" + (status.map { "<status>\($0)</status>\n" } ?? "<event>tick</event>\n") + "<summary>…</summary>\n</task-notification>"]]]]
        }

        // The lead starts a background shell; the tool call's result names its task.
        hooks.fire("tool.call", ["tool": "Bash", "tool_use_id": "t1", "command": "gh run watch", "description": "Watch CI", "run_in_background": true],
                   result: ["result": ["stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": "b1"]])
        var reports = try await deliver()
        XCTAssertEqual(reports.last?["tasks"] as? [String], ["Watch CI"])
        XCTAssertEqual(reports.last?["taskIds"] as? [String], ["b1"])
        XCTAssertEqual(c.phase(of: lead()), .running)
        XCTAssertEqual(c.phase(of: goal()), .working)
        XCTAssertNil(c.goalAttentionKind(goal()))

        // A background subagent, a background shell inside a subagent's loop and a
        // monitor are reported under the main session; a synchronous subagent's
        // backgrounded command ends with that subagent, and ordinary results add nothing.
        hooks.fire("tool.call", ["tool": "Agent", "tool_use_id": "t2", "description": "Review the parser", "prompt": "…"],
                   result: ["result": ["status": "async_launched", "agentId": "ag1", "description": "Review the parser", "prompt": "…", "outputFile": "/tmp/x"]])
        hooks.fire("tool.call", ["tool": "Bash", "tool_use_id": "t3", "agentId": "ag1", "command": "npm test", "run_in_background": true],
                   result: ["result": ["stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": "b2", "backgroundWakesOwner": true]])
        hooks.fire("tool.call", ["tool": "Bash", "tool_use_id": "t4", "agentId": "sync1", "command": "make", "run_in_background": true],
                   result: ["result": ["stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": "b3", "backgroundEndsWithFinalResponse": true]])
        hooks.fire("tool.call", ["tool": "Monitor", "tool_use_id": "t5", "description": "Tail the log", "timeout_ms": 60000, "command": "tail -f log"],
                   result: ["result": ["taskId": "m1", "timeoutMs": 60000]])
        hooks.fire("tool.call", ["tool": "Read", "tool_use_id": "t6", "file_path": "/tmp/x"], result: ["result": ["type": "text"]])
        reports = try await deliver()
        XCTAssertEqual(reports.count, 3, "one report per change")
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Watch CI", "Review the parser", "npm test", "Tail the log"])
        XCTAssertEqual(c.sessionInfo(lead())["backgroundTasks"] as? [String], ["Watch CI", "Review the parser", "npm test", "Tail the log"])

        // A monitor's event leaves it running; end notifications remove tasks,
        // including one queued in the subagent's own loop.
        hooks.fire("session.append", notification("m1", nil), door: "queue")
        _ = try await deliver()
        XCTAssertEqual(c.claudeBackgroundTasks[id]?.count, 4)
        hooks.fire("session.append", notification("b1", "completed"), door: "queue")
        var ended = notification("b2", "failed"); ended["agentId"] = "ag1"
        hooks.fire("session.append", ended, door: "queue")
        reports = try await deliver()
        XCTAssertEqual(reports.last?["tasks"] as? [String], ["Review the parser", "Tail the log"])
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Review the parser", "Tail the log"])

        // The person stops the monitor in /tasks: its notification starts no turn.
        hooks.fire("session.append", notification("m1", "killed"), door: "queue")
        _ = try await deliver()
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Review the parser"])

        // A task that ends before its tool call returns is never added.
        hooks.fire("session.append", notification("b4", "completed"), door: "queue")
        hooks.fire("tool.call", ["tool": "Bash", "tool_use_id": "t7", "command": "true", "run_in_background": true],
                   result: ["result": ["stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": "b4"]])
        _ = try await deliver()
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Review the parser"])

        // At the main turn's end Claude Code's agent list settles subagents
        // whose notification never came; with nothing left the lead is idle.
        hooks.setAgents([["id": "ag1", "description": "Review the parser", "type": "general-purpose", "status": "completed"]])
        hooks.fire("turn.complete", ["turnId": "turn-2", "answer": "Waiting for CI", "isAborted": false])
        reports = try await deliver()
        XCTAssertEqual(reports.last?["tasks"] as? [String], [])
        XCTAssertNil(c.claudeBackgroundTasks[id])
        // Notifications still in the queue would start a turn now (#378); none does.
        XCTAssertEqual(c.phase(of: lead()), .running)
        XCTAssertNil(c.goalAttentionKind(goal()))
        c.expireClaudeStartingTurns(now: Date().addingTimeInterval(6))
        XCTAssertEqual(c.phase(of: lead()), .idle)
        XCTAssertEqual(c.goalAttentionKind(goal()), .nextStepMissing)

        // When Stop does run, its list replaces the tracked one.
        hooks.fire("classic.Stop", ["background_tasks": [["id": "b9", "type": "shell", "status": "running", "description": "Deploy", "command": "./deploy"]]])
        _ = try await deliver()
        XCTAssertEqual(c.claudeBackgroundTasks[id], ["Deploy"])

        // Claude Code's notice that a classic hook was skipped is kept for inspection.
        hooks.fire("session.append", ["door": "queue", "message": ["role": "user", "content": [["type": "text", "text": "<task-notification>\nymux: its classic.Stop hook was skipped. \"managed-plugin\" runs first and sent the event on past it.\n</task-notification>"]]]], door: "queue")
        hooks.fire("session.append", ["door": "notice", "message": ["role": "user", "content": "ymux: classic.PermissionRequest hook skipped: threw Error: boom"]], door: "notice")
        _ = try await deliver()
        XCTAssertEqual(c.sessionInfo(lead())["skippedClaudeHooks"] as? [String], ["classic.Stop (managed-plugin)", "classic.PermissionRequest (threw Error: boom)"])
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        XCTAssertEqual(c.sessionInfo(lead())["skippedClaudeHooks"] as? [String], [], "a new Claude process starts without the old one's notices")
        XCTAssertEqual(hooks.failures, [])
    }

    // Claude Code's hooks around a background task's notification, in the order
    // 2.1.331 fires them (#378).
    private func taskNotification(_ task: String, _ status: String = "completed") -> String {
        "<task-notification>\n<task-id>\(task)</task-id>\n<status>\(status)</status>\n<summary>…</summary>\n</task-notification>"
    }
    private func queueRecord(_ text: String) -> [String: Any] {
        ["door": "queue", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
    }
    private func submission(_ text: String, turn: String? = nil) -> [String: Any] {
        var e: [String: Any] = ["text": text, "wait": false, "origin": ["kind": "task-notification"]]
        if let turn { e["turnId"] = turn }
        return e
    }

    /// The stalled-goal check and the goal's warning wait for the turn that a background
    /// task's notification is starting, from the moment the last task ends (#378).
    @MainActor func testStalledCheckWaitsForTheTurnANotificationStarts() async throws {
        // The session was idle (the notification is delivered at once and its queue record
        // follows), or the queue record comes first.
        for recordFirst in [false, true] {
            let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
            let id = try save(root) { owner, goal in
                owner.activity = "Idle"; goal.reviewEvents?[0].delivery = "consumed"
            }
            let c = try restart(root)
            _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
            func goal() -> Goal { c.state.goals![0] }
            func lead() -> Session { c.state.sessions[0] }
            let hooks = PluginHooks()
            func deliver() async throws {
                for (operation, body) in hooks.take() where ["background", "queued", "prompt", "poll", "event", "hook-error"].contains(operation) {
                    XCTAssertNotEqual(operation, "hook-error", "\(body)")
                    _ = try await c.claudeRequest(id, operation: operation, body: body)
                    let label = "\(operation), recordFirst \(recordFirst)"
                    XCTAssertNil(c.goalAttentionKind(goal()), label)
                    try c.reconcileGoals()
                    XCTAssertEqual(goal().reviewState, "none", label)
                    XCTAssertFalse(goal().repairRequested, label)
                }
            }
            hooks.fire("tool.call", ["tool": "Bash", "tool_use_id": "t1", "command": "./jobs", "description": "Four jobs", "run_in_background": true],
                       result: ["result": ["backgroundTaskId": "b1"]])
            try await deliver()
            XCTAssertEqual(c.phase(of: lead()), .running)

            // The shell ends. The person's own hooks hold the notification's turn back.
            let text = taskNotification("b1")
            if recordFirst { hooks.fire("session.append", queueRecord(text), door: "queue"); try await deliver() }
            hooks.hold("prompt.submit", submission(text), key: "submit")
            try await deliver()
            if !recordFirst { hooks.fire("session.append", queueRecord(text), door: "queue"); try await deliver() }
            XCTAssertNil(c.claudeBackgroundTasks[id])
            XCTAssertEqual(lead().activity, "Idle"); XCTAssertNil(lead().activeTurn)
            XCTAssertEqual(c.phase(of: lead()), .running); XCTAssertEqual(c.phase(of: goal()), .working)
            XCTAssertNil(c.claudeQueued[id], "a delivered message no longer counts as queued")
            XCTAssertEqual(HostWorkspaceMapping.hostStatus(c).claudeStartingTurns, [id], "a remote client sees it too")
            // Heartbeats keep it up for as long as those hooks take.
            hooks.advance(20); c.claudeTurnStartingAt[id] = .distantPast
            hooks.context.evaluateScript("poll($)"); try await deliver()
            hooks.release("submit", result: ["text": text]); hooks.context.evaluateScript("poll($)"); try await deliver()

            hooks.fire("turn.start", ["turnId": "turn-2", "text": text])
            try await deliver()
            XCTAssertEqual(c.goalWork(goal()).map(\.id), [id])
            XCTAssertEqual(lead().activity, "Running"); XCTAssertEqual(c.claudeStartingTurns, [])

            // That turn ends with nothing recorded: the check is due again, with no delay.
            hooks.fire("turn.complete", ["turnId": "turn-2", "answer": "Done", "isAborted": false])
            for (operation, body) in hooks.take() where operation == "event" { _ = try await c.claudeRequest(id, operation: operation, body: body) }
            XCTAssertEqual(c.claudeStartingTurns, [])
            XCTAssertEqual(c.goalAttentionKind(goal()), .nextStepMissing)
            XCTAssertEqual(hooks.failures, [])
        }
    }

    /// A shell stopped in /tasks queues a notification that starts no turn: the stalled
    /// check runs a few seconds later, and ymux can still prompt the lead (#378, #253).
    @MainActor func testANotificationThatStartsNoTurnHoldsTheStalledCheckBriefly() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, goal in owner.activity = "Idle"; goal.reviewEvents?[0].delivery = "consumed" }
        let c = try restart(root)
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        let hooks = PluginHooks()
        hooks.fire("session.append", queueRecord(taskNotification("b1", "killed")), door: "queue")
        for (operation, body) in hooks.take() where operation == "queued" { _ = try await c.claudeRequest(id, operation: operation, body: body) }
        try c.reconcileGoals()
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        XCTAssertNil(c.goalAttentionKind(c.state.goals![0]))
        // The dequeue never comes, so the plugin's heartbeat stops reporting a turn.
        hooks.advance(6); hooks.context.evaluateScript("poll($)")
        XCTAssertEqual(hooks.take().last { $0.0 == "poll" }?.1["starting"] as? Bool, false)
        XCTAssertEqual(hooks.command("c1").submitted, ["review c1"])
        XCTAssertNotNil(c.claudeQueued[id], "the notification itself is still queued")
        try c.reconcileGoals(now: Date().addingTimeInterval(6))
        XCTAssertEqual(c.state.goals![0].reviewReason, "No active work or next step is recorded")
        // A closed terminal takes it along.
        c.noteClaudeTurnStarting(id); XCTAssertEqual(c.claudeStartingTurns, [id])
        c.claudeTerminalExited(id); XCTAssertEqual(c.claudeStartingTurns, [])
    }

    /// Where a plugin above ymux's passes its hooks over, Claude Code 2.1.332 queues a notice that
    /// says so, once per process and hook (Stop's as the turn ends, Notification's a minute later),
    /// and starts no turn for it; the next prompt takes it along (measured for #390). It isn't a
    /// message for the agent: nothing counts as queued, and ymux's next prompt isn't held for it.
    @MainActor func testASkippedHookNoticeIsntAQueuedMessage() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = try save(root) { owner, goal in owner.activity = "Idle"; goal.reviewEvents?[0].delivery = "consumed" }
        let c = try restart(root)
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        let hooks = PluginHooks()
        func deliver() async throws {
            for (operation, body) in hooks.take() where ["queued", "hook-skipped"].contains(operation) { _ = try await c.claudeRequest(id, operation: operation, body: body) }
        }
        func notice(_ plugin: String, _ hook: String) -> String {
            "<task-notification>\n\(plugin): its \(hook) hook was skipped. \"managed-plugin\" runs first and sent the event on past it.\n</task-notification>"
        }
        hooks.fire("turn.start", ["turnId": "t1", "text": "Check"])
        hooks.fire("session.append", queueRecord(notice("ymux", "classic.Stop")), door: "queue")
        hooks.fire("turn.complete", ["turnId": "t1", "answer": "Checked", "isAborted": false, "reason": "answer"])
        hooks.fire("session.append", queueRecord(notice("ymux", "classic.Notification")), door: "queue")
        hooks.fire("session.append", queueRecord(notice("easel", "classic.Stop")), door: "queue")
        try await deliver()
        XCTAssertNil(c.claudeQueued[id])
        XCTAssertEqual(c.sessionInfo(c.state.sessions[0])["skippedClaudeHooks"] as? [String], ["classic.Stop (managed-plugin)", "classic.Notification (managed-plugin)"])
        XCTAssertEqual(hooks.context.evaluateScript("pendingQueued()").toInt32(), 0)
        XCTAssertEqual(hooks.command("c1").error, "", "ymux's next prompt isn't held for them")
        XCTAssertEqual(hooks.context.evaluateScript("pendingQueued()").toInt32(), 0)
        // The next turn takes them along: a prompt into the turn, then the queue's record of it.
        hooks.fire("turn.start", ["turnId": "t2", "text": "review c1"])
        for text in [notice("ymux", "classic.Stop"), notice("ymux", "classic.Notification"), notice("easel", "classic.Stop")] {
            _ = hooks.submit(submission(text, turn: "t2"))
            hooks.fire("session.append", queueRecord(text), door: "queue")
        }
        try await deliver()
        XCTAssertNil(c.claudeQueued[id]); XCTAssertEqual(hooks.context.evaluateScript("pendingQueued()").toInt32(), 0)
        // A task's notification still is a message for it.
        hooks.fire("turn.complete", ["turnId": "t2", "answer": "Done", "isAborted": false, "reason": "answer"])
        hooks.fire("session.append", queueRecord(taskNotification("b1", "killed")), door: "queue")
        try await deliver()
        XCTAssertNotNil(c.claudeQueued[id]); XCTAssertEqual(hooks.context.evaluateScript("pendingQueued()").toInt32(), 1)
        XCTAssertEqual(hooks.failures, [])
    }

    /// The plugin refuses a prompt that would only wait behind a turn Claude Code is
    /// about to start, so ymux keeps it as not delivered (#378).
    @MainActor func testPluginRefusesPromptsWhileClaudeStartsATurnItself() async throws {
        let hooks = PluginHooks()
        func assertRefused(_ id: String, operation: String = "prompt", line: UInt = #line) {
            let result = hooks.command(id, operation: operation)
            XCTAssertTrue(result.error?.contains("Claude is busy") == true, result.error ?? "no acknowledgement", line: line)
            XCTAssertEqual(result.submitted, [], line: line)
        }
        func assertSubmitted(_ id: String, line: UInt = #line) {
            let result = hooks.command(id)
            XCTAssertEqual(result.error, "", line: line)
            XCTAssertEqual(result.submitted, ["review " + id], line: line)
        }
        assertSubmitted("idle")

        // Queued while idle, taken out of the queue, and entered without its turn.start yet.
        let first = taskNotification("b1")
        hooks.fire("session.append", queueRecord(first), door: "queue")
        assertRefused("queued"); assertRefused("queued-clear", operation: "clear")
        hooks.advance(4)
        hooks.hold("prompt.submit", submission(first), key: "first")
        hooks.advance(20)
        assertRefused("delivering")
        hooks.release("first", result: ["text": first])
        assertRefused("entered")
        hooks.fire("turn.start", ["turnId": "turn-1", "text": first])
        assertRefused("running")
        hooks.fire("turn.complete", ["turnId": "turn-1", "answer": "", "isAborted": false])
        assertSubmitted("after-turn-1")

        // Delivered to an idle session at once: its queue record follows the delivery and
        // must not count as a message still waiting.
        let second = taskNotification("b2")
        hooks.hold("prompt.submit", submission(second), key: "second")
        hooks.fire("session.append", queueRecord(second), door: "queue")
        assertRefused("starting")
        hooks.fire("turn.start", ["turnId": "turn-2", "text": second])
        hooks.release("second", result: ["text": second])
        hooks.fire("turn.complete", ["turnId": "turn-2", "answer": "", "isAborted": false])
        assertSubmitted("after-turn-2")

        // Delivered into a running turn: the door fires again, and no turn follows.
        let third = taskNotification("b3")
        hooks.fire("turn.start", ["turnId": "turn-3", "text": "go"])
        hooks.fire("session.append", queueRecord(third), door: "queue")
        hooks.fire("prompt.submit", submission(third, turn: "turn-3"), result: ["text": third])
        hooks.fire("session.append", queueRecord(third), door: "queue")
        hooks.fire("turn.complete", ["turnId": "turn-3", "answer": "", "isAborted": false])
        assertSubmitted("after-turn-3")

        // Queued during a turn and delivered as it ends, before the plugin hears the end.
        let fourth = taskNotification("b4")
        hooks.fire("turn.start", ["turnId": "turn-4", "text": "go"])
        hooks.fire("session.append", queueRecord(fourth), door: "queue")
        hooks.hold("prompt.submit", submission(fourth), key: "fourth")
        hooks.fire("turn.complete", ["turnId": "turn-4", "answer": "", "isAborted": false])
        assertRefused("between-turns")
        hooks.release("fourth", result: ["text": fourth])
        hooks.fire("turn.start", ["turnId": "turn-5", "text": fourth])
        hooks.fire("turn.complete", ["turnId": "turn-5", "answer": "", "isAborted": false])
        assertSubmitted("after-turn-5")

        // Still queued when a turn ends: it starts the next one.
        hooks.fire("turn.start", ["turnId": "turn-6", "text": "go"])
        hooks.fire("session.append", queueRecord(taskNotification("b5")), door: "queue")
        hooks.fire("turn.complete", ["turnId": "turn-6", "answer": "", "isAborted": false])
        assertRefused("turn-end"); hooks.advance(6); assertSubmitted("not-forever")

        // A submission another hook drops starts nothing.
        hooks.fire("prompt.submit", submission(taskNotification("b6")), result: ["drop": "no"])
        assertSubmitted("after-drop")
        XCTAssertEqual(hooks.failures, [])
    }

    /// A worker blocked on a dialog in its Claude terminal that raises no
    /// PermissionRequest (computer-use's app access, an MCP server's question)
    /// needs you, and its manager hears about it; it clears once answered.
    /// Ordinary long tool calls never count (owner report, 2026-11-10).
    @MainActor func testDialogsWithoutPermissionRequestNeedYou() async throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let ownerID = try save(root) { owner, _ in owner.activity = "Idle" }
        let c = try restart(root)
        var worker = Session(projectID: root.path, title: "Worker", workspace: root.path)
        worker.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        worker.threadID = "owner-thread"; worker.parentID = ownerID; worker.goalID = c.state.goals![0].id
        c.state.sessions.append(worker); c.claudePlugins[worker.id] = root.appendingPathComponent("binding")
        let id = worker.id
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "owner-thread"])
        func goal() -> Goal { c.state.goals![0] }
        func session() -> Session { c.state.sessions.first { $0.id == id }! }
        func requests() -> [String] { c.attention.filter { $0.sessionID == id }.map { $0.title + ": " + String(describing: $0.params["tool"] ?? "") } }
        func managerHeard() -> [String] { (c.state.supervisorUpdates ?? []).filter { $0.sourceID == id && $0.kind == "Needs human input" }.map(\.detail) }
        let hooks = PluginHooks()
        func deliver() async throws {
            for (operation, body) in hooks.take() where ["attention", "attention-resolved", "hook-error"].contains(operation) {
                XCTAssertNotEqual(operation, "hook-error", "\(body)")
                _ = try await c.claudeRequest(id, operation: operation, body: body)
            }
        }
        XCTAssertEqual(c.phase(of: session()), .idle)

        // A long foreground command runs with no dialog: nothing needs you.
        hooks.hold("tool.call", ["tool": "Bash", "tool_use_id": "t1", "command": "swift test"], key: "t1")
        XCTAssertEqual(hooks.elapse(), [], "no timer for an ordinary tool")
        try await deliver()
        XCTAssertEqual(requests(), [])

        // computer-use asks for app access: no PermissionRequest, only a Notification ~6 s in.
        hooks.hold("tool.call", ["tool": "mcp__computer-use__request_access", "tool_use_id": "t2", "apps": ["ymux Dev"]], key: "t2")
        hooks.fire("classic.Notification", ["hook_event_name": "Notification", "message": "Claude needs your permission", "notification_type": "permission_prompt"])
        try await deliver()
        XCTAssertEqual(requests(), ["Approval needed: mcp__computer-use__request_access"], "the dialog's call, not the Bash that was already running")
        XCTAssertEqual(c.phase(of: session()), .needsYou)
        XCTAssertEqual(c.phase(of: goal()), .needsYou)
        XCTAssertEqual(managerHeard(), ["Answer in the Claude Code terminal: mcp__computer-use__request_access"])
        // Claude Code's idle reminder and other notifications raise nothing more.
        for type in ["idle_prompt", "auth_success", "elicitation_response", "computer_use_enter"] {
            hooks.fire("classic.Notification", ["hook_event_name": "Notification", "message": "…", "notification_type": type])
        }
        hooks.elapse()
        try await deliver()
        XCTAssertEqual(requests().count, 1)
        // The person answers; the call returns.
        hooks.release("t2")
        try await deliver()
        XCTAssertEqual(requests(), [])
        XCTAssertNotEqual(c.phase(of: session()), .needsYou)

        // With classic hooks skipped (#272) the access request still counts once
        // it has run for a few seconds; one that returns first never does.
        hooks.hold("tool.call", ["tool": "mcp__computer-use__request_access", "tool_use_id": "t3", "apps": ["TextEdit"]], key: "t3")
        hooks.release("t3")
        XCTAssertEqual(hooks.elapse(), [], "a call that returned cancels its timer")
        hooks.hold("tool.call", ["tool": "mcp__computer-use__request_access", "tool_use_id": "t4", "apps": ["TextEdit"]], key: "t4")
        try await deliver()
        XCTAssertEqual(requests(), [])
        XCTAssertEqual(hooks.elapse(), [3000])
        try await deliver()
        XCTAssertEqual(requests(), ["Approval needed: mcp__computer-use__request_access"])
        hooks.release("t4")
        try await deliver()
        XCTAssertEqual(requests(), [])

        // An MCP server's question goes under its own tool, even with a later
        // call running, and clears when answered while that tool keeps working.
        hooks.hold("tool.call", ["tool": "mcp__my_server__ask", "tool_use_id": "t5"], key: "t5")
        hooks.hold("tool.call", ["tool": "Read", "tool_use_id": "t6", "file_path": "/tmp/x"], key: "t6")
        hooks.fire("classic.Elicitation", ["hook_event_name": "Elicitation", "mcp_server_name": "my server", "message": "Pick a colour", "mode": "form"])
        try await deliver()
        XCTAssertEqual(requests(), [], "a question answered within seconds, or by a hook, raises nothing")
        hooks.fire("classic.Notification", ["hook_event_name": "Notification", "message": "Claude Code needs your input", "notification_type": "elicitation_dialog"])
        try await deliver()
        XCTAssertEqual(requests(), ["Input needed: mcp__my_server__ask"])
        hooks.fire("classic.ElicitationResult", ["hook_event_name": "ElicitationResult", "mcp_server_name": "my server", "mode": "form", "action": "accept"])
        try await deliver()
        XCTAssertEqual(requests(), [])
        hooks.release("t5"); hooks.release("t6"); hooks.release("t1")
        try await deliver()

        // A dialog with no call open (an auto-mode notice) is filed under the
        // session and clears when Claude Code moves on.
        hooks.fire("classic.Notification", ["hook_event_name": "Notification", "message": "Auto mode can't check actions in this session and needs your choice", "notification_type": "agent_needs_input"])
        try await deliver()
        XCTAssertEqual(requests(), ["Input needed: Claude Code dialog"])
        hooks.fire("tool.call", ["tool": "Read", "tool_use_id": "t7", "file_path": "/tmp/x"], result: ["result": ["type": "text"]])
        try await deliver()
        XCTAssertEqual(requests(), [])
        XCTAssertEqual(hooks.failures, [])
    }
    #endif
}
