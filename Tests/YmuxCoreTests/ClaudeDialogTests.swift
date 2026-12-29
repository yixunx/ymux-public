import XCTest
@testable import YmuxCore

/// Claude Code's approvals and questions, answered in ymux while its terminal shows its own dialog.
final class ClaudeDialogTests: XCTestCase {
    @MainActor private func fixture() async throws -> (Coordinator, String, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-claude-dialog-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var worker = Session(projectID: root.path, title: "Worker", workspace: "/work")
        worker.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low"); worker.threadID = "thread"
        c.state.sessions = [worker]
        c.claudePlugins[worker.id] = root.appendingPathComponent("binding")
        c.claudeDialogWait = 0.4; c.claudeAnswerWait = 0.5
        _ = try await c.claudeRequest(worker.id, operation: "ready", body: ["binding": "binding", "threadId": "thread"])
        return (c, worker.id, root)
    }
    @MainActor private func dialog(_ c: Coordinator, _ id: String, _ body: Object) async throws -> Object {
        try await c.claudeRequest(id, operation: "dialog", body: ["binding": "binding"].merging(body) { $1 })
    }
    private let bash: Object = ["dialogId": "d", "tool": "Bash", "input": ["command": "git push", "description": "Push the branch"], "answerable": true]

    @MainActor func testApprovalWaitsInTheRequestUntilTheUserAnswers() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        // The wait is over without an answer; the plugin asks again, now without the fields.
        var reply = try await dialog(c, id, bash.merging(["hold": true]) { $1 })
        XCTAssertTrue(reply.isEmpty)
        let asked = try XCTUnwrap(c.attention.first)
        XCTAssertEqual(asked.card?.title, "Push the branch"); XCTAssertEqual(asked.card?.command, "git push"); XCTAssertTrue(asked.isAnsweredInCard)
        async let held = dialog(c, id, ["dialogId": "d", "hold": true])
        try await Task.sleep(nanoseconds: 150_000_000)
        try await c.answer(asked, response: ["decision": "deny"])
        reply = try await held
        XCTAssertEqual(string(object(reply["answer"])["decision"]), "deny")
        XCTAssertTrue(c.attention.isEmpty)
        do { try await c.answer(asked, response: ["decision": "allow_once"]); XCTFail("Answered twice") } catch {}
        // A request that arrives after the end doesn't bring it back.
        reply = try await dialog(c, id, bash)
        XCTAssertEqual(reply["closed"] as? Bool, true); XCTAssertTrue(c.attention.isEmpty)
        // The plugin never got the answer and asks again: it's still the user's answer, until the dialog is over.
        reply = try await dialog(c, id, ["dialogId": "d", "hold": true])
        XCTAssertEqual(string(object(reply["answer"])["decision"]), "deny")
        _ = try await c.claudeRequest(id, operation: "attention-resolved", body: ["binding": "binding", "dialogId": "d"])
        reply = try await dialog(c, id, ["dialogId": "d", "hold": true])
        XCTAssertNil(reply["answer"]); XCTAssertEqual(reply["closed"] as? Bool, true); XCTAssertTrue(c.claudeTakenAnswers.isEmpty)
    }
    /// Claude Code gave up on a request that still waits here. It takes the answer; so does the one that replaced it.
    @MainActor func testAnswerReachesTheRequestThatReplacedAnother() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        async let lost = dialog(c, id, bash.merging(["hold": true]) { $1 })
        try await Task.sleep(nanoseconds: 50_000_000)
        async let held = dialog(c, id, ["dialogId": "d", "hold": true])
        try await Task.sleep(nanoseconds: 50_000_000)
        try await c.answer(try XCTUnwrap(c.attention.first), response: ["decision": "allow_once"])
        let replies = try await [lost, held]
        XCTAssertEqual(replies.map { string(object($0["answer"])["decision"]) }, ["allow_once", "allow_once"])
    }
    @MainActor func testTerminalAnswerClosesTheCard() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        async let held = dialog(c, id, bash.merging(["hold": true]) { $1 })
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(c.attention.count, 1)
        _ = try await c.claudeRequest(id, operation: "attention-resolved", body: ["binding": "binding", "dialogId": "d"])
        let reply = try await held
        XCTAssertEqual(reply["closed"] as? Bool, true); XCTAssertTrue(c.attention.isEmpty)
    }
    /// The user must not see "sent" while Claude Code still waits, nor have an old answer taken later.
    @MainActor func testAnswerNobodyTakesFails() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await dialog(c, id, bash)
        let asked = try XCTUnwrap(c.attention.first)
        do { try await c.answer(asked, response: ["decision": "allow_once"]); XCTFail("Nothing took it") }
        catch { XCTAssertEqual(error.localizedDescription, "Claude Code didn't take the answer. Answer in its terminal.") }
        XCTAssertEqual(c.attention.first?.card?.inTerminal, true)
        let reply = try await dialog(c, id, ["dialogId": "d", "hold": true])
        XCTAssertNil(reply["answer"])
    }
    @MainActor func testWhatClaudeCodeOnlyDrawsLeadsToTheTerminal() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await dialog(c, id, ["dialogId": "d", "tool": "Bash", "input": ["command": "rm x"], "reason": "Outside the working folder"])
        let asked = try XCTUnwrap(c.attention.first), card = try XCTUnwrap(asked.card)
        XCTAssertTrue(card.inTerminal); XCTAssertTrue(card.options.isEmpty); XCTAssertEqual(card.reason, "Outside the working folder")
        do { try await c.answer(asked, response: ["decision": "allow_once"]); XCTFail("ymux can't answer it") } catch {}
        // PermissionRequest reached ymux after all: the same card gets its buttons and keeps the reason.
        _ = try await dialog(c, id, ["dialogId": "d", "tool": "Bash", "answerable": true])
        XCTAssertEqual(c.attention.count, 1); XCTAssertEqual(c.attention[0].card?.options.map(\.id), ["allow_once", "deny"]); XCTAssertEqual(c.attention[0].card?.reason, "Outside the working folder")
    }
    @MainActor func testQuestionsAreAnsweredUnderTheirText() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let questions: [Object] = [["question": "Which color?", "header": "Color", "options": [["label": "Blue", "description": "Cool"]], "multiSelect": false],
                                   ["question": "Sizes?", "header": "Size", "options": [["label": "S"], ["label": "M"]], "multiSelect": true]]
        async let held = dialog(c, id, ["dialogId": "q", "tool": "AskUserQuestion", "input": ["questions": questions], "answerable": true, "hold": true])
        try await Task.sleep(nanoseconds: 100_000_000)
        let asked = try XCTUnwrap(c.attention.first), card = try XCTUnwrap(asked.card)
        XCTAssertEqual(asked.title, "Question"); XCTAssertTrue(card.questions[1].multiple)
        do { try await c.answer(asked, response: ["answers": ["Which color?": ["answers": ["Blue"]]]]); XCTFail("One is missing") } catch {}
        try await c.answer(asked, response: try XCTUnwrap(card.response(answers: ["Which color?": ["Blue"], "Sizes?": ["S", "M"]])))
        let reply = try await held
        XCTAssertEqual(object(object(reply["answer"])["answers"]) as? [String: String], ["Which color?": "Blue", "Sizes?": "S, M"])
    }
    @MainActor func testTurnEndKeepsASubagentsDialog() async throws {
        let (c, id, root) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await dialog(c, id, bash)
        _ = try await dialog(c, id, ["dialogId": "sub", "tool": "Bash", "input": ["command": "ls"], "agentId": "agent", "answerable": true])
        c.endClaudeTurnRequests(id)
        XCTAssertEqual(c.attention.map(\.id), ["claude:\(id):sub"])
        // Nor does it take back what the subagent was told, in case that response was lost.
        let asked = try XCTUnwrap(c.attention.first)
        async let held = dialog(c, id, ["dialogId": "sub", "hold": true])
        try await Task.sleep(nanoseconds: 50_000_000)
        try await c.answer(asked, response: ["decision": "deny"]); _ = try await held
        c.endClaudeTurnRequests(id)
        let again = try await dialog(c, id, ["dialogId": "sub", "hold": true])
        XCTAssertEqual(string(object(again["answer"])["decision"]), "deny")
        // A new process knows neither.
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": "thread"])
        XCTAssertTrue(c.attention.isEmpty); XCTAssertTrue(c.claudeDialogs.isEmpty)
    }
    func testCardSaysWhatIsRemembered() {
        func option(_ suggestions: [Object]) -> Object? {
            (ClaudeDialogCard.params(["tool": "Bash", "input": ["command": "x"], "suggestions": suggestions, "answerable": true], workspace: "/work")["options"] as? [Object])?.first { string($0["id"]) == "allow_similar" }
        }
        let rule: Object = ["type": "addRules", "behavior": "allow", "destination": "localSettings", "rules": [["toolName": "Bash", "ruleContent": "git push:*"]]]
        XCTAssertEqual(string(option([rule])?["label"]), "Always allow"); XCTAssertEqual(string(option([rule])?["note"]), "Allows `Bash(git push:*)` in this project.")
        let session: [Object] = [["type": "addDirectories", "directories": ["/tmp/x"], "destination": "session"], ["type": "setMode", "mode": "acceptEdits", "destination": "session"]]
        XCTAssertEqual(string(option(session)?["label"]), "Allow for session")
        XCTAssertEqual(string(option(session)?["note"]), "Adds `/tmp/x` to the working folders in this session; turns on accept edits mode in this session.")
        XCTAssertNil(option([])); XCTAssertNil(option([["type": "setMode", "mode": "bypassPermissions", "destination": "session"]]), "ymux doesn't offer what it can't describe")
        let edit = AgentRequestCard(normalized: ClaudeDialogCard.params(["tool": "Edit", "input": ["file_path": "/work/a.txt", "old_string": "a", "new_string": "b"], "answerable": true], workspace: "/work"), title: "")
        XCTAssertEqual(edit?.changes.first?.diff, "-a\n+b"); XCTAssertEqual(edit?.title, "Edit a.txt")
        // What a file tool does beyond the lines it names.
        func file(_ tool: String, _ input: Object) -> AgentRequestCard? { AgentRequestCard(normalized: ClaudeDialogCard.params(["tool": tool, "input": input, "answerable": true], workspace: "/work", exists: { $0 == "/work/old.txt" }), title: "") }
        let new = file("Write", ["file_path": "/work/new.txt", "content": "hi"]), old = file("Write", ["file_path": "/work/old.txt", "content": "hi"])
        XCTAssertEqual(new?.title, "Create new.txt"); XCTAssertEqual(new?.changes.first?.kind, "add")
        XCTAssertEqual(old?.title, "Overwrite old.txt"); XCTAssertEqual(old?.changes.first?.kind, "replace")
        XCTAssertEqual(file("Edit", ["file_path": "/work/a", "old_string": "a", "new_string": "b", "replace_all": true])?.changes.first?.diff, "@@ every match in the file @@\n-a\n+b")
        XCTAssertEqual(file("NotebookEdit", ["notebook_path": "/work/n.ipynb", "cell_id": "c1", "new_source": "x"])?.changes.first?.diff, "@@ replaces the cell c1 @@\n+x")
        XCTAssertEqual(file("NotebookEdit", ["notebook_path": "/work/n.ipynb", "cell_id": "c1", "edit_mode": "delete", "new_source": ""])?.changes.first?.diff, "@@ deletes the cell c1 @@")
        let plan = AgentRequestCard(normalized: ClaudeDialogCard.params(["tool": "ExitPlanMode", "input": ["plan": "1. Do it"], "answerable": true], workspace: "/work"), title: "")
        XCTAssertEqual(plan?.detail, "1. Do it"); XCTAssertEqual(plan?.options.map(\.label), ["Approve plan", "Keep planning"])
    }

    #if canImport(JavaScriptCore)
    private typealias Hooks = ClaudeOwnerRecoveryTests.PluginHooks
    private let question: [String: Any] = ["tool": "AskUserQuestion", "tool_use_id": "q1", "questions": [["question": "Which?", "options": [["label": "One", "preview": "1"], ["label": "Two"]]]]]
    @MainActor private func check(_ requests: [(String, Object)]) { for (name, body) in requests { XCTAssertNotEqual(name, "hook-error", "\(body)") } }

    @MainActor func testPluginAnswersAQuestionFromYmux() {
        let hooks = Hooks()
        hooks.run("tool.call", question, key: "native")
        let sent = hooks.take(); check(sent)
        XCTAssertEqual(string(sent.first { $0.0 == "dialog" }?.1["tool"]), "AskUserQuestion")
        XCTAssertNil(hooks.outcome("native"))
        hooks.release("dialog", result: ["answer": ["answers": ["Which?": "One"]]])
        let result = object(hooks.outcome("native")?["result"])
        XCTAssertEqual(object(result["answers"]) as? [String: String], ["Which?": "One"]); XCTAssertEqual(string(object(object(result["annotations"])["Which?"])["preview"]), "1")
        XCTAssertTrue(hooks.take().contains { $0.0 == "attention-resolved" && !string($0.1["dialogId"]).isEmpty })
        XCTAssertEqual(hooks.failures, [])
    }
    @MainActor func testPluginLeavesAQuestionToTheTerminal() {
        let hooks = Hooks()
        hooks.run("tool.call", question, key: "native")
        hooks.release("native", result: ["result": ["answers": ["Which?": "Two"]]])
        XCTAssertEqual(object(object(hooks.outcome("native")?["result"])["answers"]) as? [String: String], ["Which?": "Two"])
        XCTAssertTrue(hooks.take().contains { $0.0 == "attention-resolved" && !string($0.1["dialogId"]).isEmpty })
    }
    @MainActor func testPluginDecidesAnApproval() {
        let suggestions: [[String: Any]] = [["type": "setMode", "mode": "acceptEdits", "destination": "session"]]
        func ask(_ tool: String, _ input: [String: Any], answer: [String: Any], others: [String: Any] = [:]) -> Object {
            let hooks = Hooks()
            hooks.run("tool.call", ["tool": tool, "tool_use_id": "t1"].merging(input) { $1 }, key: "call")
            hooks.run("classic.PermissionRequest", ["tool_name": tool, "tool_input": input, "permission_suggestions": suggestions], key: "ask")
            let opened = hooks.take(); check(opened)
            XCTAssertTrue(string(opened.first { $0.0 == "dialog" }?.1["dialogId"]).hasPrefix("t1."), "Filed under the call it's for")
            hooks.release("ask", result: others)
            if others.isEmpty { hooks.release("dialog", result: ["answer": answer]) }
            XCTAssertEqual(hooks.failures, [])
            return object(hooks.outcome("ask")?["decision"])
        }
        XCTAssertEqual(string(ask("Bash", ["command": "ls"], answer: ["decision": "allow_once"])["behavior"]), "allow")
        XCTAssertNil(ask("Bash", ["command": "ls"], answer: ["decision": "allow_once"])["updatedPermissions"])
        XCTAssertNotNil(ask("Bash", ["command": "ls"], answer: ["decision": "allow_similar"])["updatedPermissions"])
        let denied = ask("Bash", ["command": "ls"], answer: ["decision": "deny"])
        XCTAssertEqual(string(denied["behavior"]), "deny"); XCTAssertEqual(string(denied["message"]), "The user denied this in ymux.")
        XCTAssertEqual(string(object(ask("ExitPlanMode", ["plan": "p"], answer: ["decision": "allow_once"])["updatedInput"])["plan"]), "p")
        // A decision by the user's own hooks stands.
        XCTAssertEqual(string(ask("Bash", ["command": "ls"], answer: [:], others: ["decision": ["behavior": "deny"]])["behavior"]), "deny")
    }
    /// Claude Code draws the approval, but a managed plugin keeps PermissionRequest from ymux (#272).
    @MainActor func testPluginShowsAnApprovalItOnlySeesDrawn() {
        let hooks = Hooks()
        hooks.run("tool.call", ["tool": "Bash", "tool_use_id": "t1", "command": "rm x"], key: "call")
        let drawn: [String: Any] = ["props": ["tool": "Bash", "input": ["command": "rm x"], "tool_use_id": "t1", "reason": "Outside the folder"]]
        hooks.fire("ui.render", drawn); hooks.elapse()
        let sent = hooks.take(); check(sent)
        let shown = sent.filter { $0.0 == "dialog" }.map(\.1)
        XCTAssertEqual(shown.count, 1); XCTAssertEqual(string(shown[0]["reason"]), "Outside the folder"); XCTAssertNil(shown[0]["answerable"]); XCTAssertNil(shown[0]["hold"])
        hooks.fire("ui.render", drawn); hooks.elapse()
        XCTAssertFalse(hooks.take().contains { $0.0 == "dialog" }, "Drawn again at a resize")
        // Its Notification a few seconds later isn't a second request.
        hooks.fire("classic.Notification", ["notification_type": "permission_prompt", "message": "Claude needs your permission"])
        XCTAssertFalse(hooks.take().contains { $0.0 == "attention" })
        // Approved: the command runs, and the request is over before it ends.
        hooks.fire("tool.run", ["tool_use_id": "t1"])
        XCTAssertTrue(hooks.take().contains { $0.0 == "attention-resolved" && string($0.1["dialogId"]) == string(shown[0]["dialogId"]) })
    }
    /// Two subagents ask for the same command at once. Each answer goes to the one it was given for.
    @MainActor func testPluginKeepsEqualApprovalsApart() throws {
        let hooks = Hooks()
        for agent in ["a", "b"] {
            hooks.run("tool.call", ["tool": "Bash", "tool_use_id": "call-" + agent, "agentId": agent, "command": "make"], key: "call-" + agent)
        }
        func ask(_ agent: String?, _ key: String) throws -> String {
            _ = hooks.take()
            hooks.run("classic.PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make"], "permission_suggestions": []].merging(agent.map { ["agent_id": $0] } ?? [:]) { $1 }, key: key)
            let sent = hooks.take(); check(sent)
            hooks.release(key, result: [:])
            return string(try XCTUnwrap(sent.first { $0.0 == "dialog" }).1["dialogId"])
        }
        // Asked in the other order than called.
        let b = try ask("b", "ask-b"), a = try ask("a", "ask-a"), unknown = try ask(nil, "ask-unknown")
        XCTAssertTrue(a.hasPrefix("call-a.")); XCTAssertTrue(b.hasPrefix("call-b.")); XCTAssertTrue(unknown.hasPrefix("dialog."), "Whose it is can't be told, so it has a card of its own")
        hooks.release("dialog " + a, result: ["answer": ["decision": "deny"]])
        XCTAssertEqual(string(object(hooks.outcome("ask-a")?["decision"])["behavior"]), "deny")
        XCTAssertNil(hooks.outcome("ask-b")); XCTAssertNil(hooks.outcome("ask-unknown"))
        hooks.release("dialog " + b, result: ["answer": ["decision": "allow_once"]])
        XCTAssertEqual(string(object(hooks.outcome("ask-b")?["decision"])["behavior"]), "allow")
        XCTAssertNil(hooks.outcome("ask-unknown")); XCTAssertEqual(hooks.failures, [])
    }
    /// One agent runs the same command twice at once: which call an approval is for can't be told,
    /// so starting one of them leaves both cards, and an answer still arrives.
    @MainActor func testPluginDoesNotGuessBetweenEqualCalls() throws {
        let hooks = Hooks()
        let input: [String: Any] = ["command": "make"]
        for call in ["t1", "t2", "t3"] { hooks.run("tool.call", ["tool": "Bash", "tool_use_id": call, "command": call == "t3" ? "ls" : "make"], key: call) }
        func ask(_ key: String) throws -> String {
            _ = hooks.take()
            hooks.run("classic.PermissionRequest", ["tool_name": "Bash", "tool_input": input], key: key)
            let sent = hooks.take(); check(sent)
            return string(try XCTUnwrap(sent.first { $0.0 == "dialog" }).1["dialogId"])
        }
        func closed() -> [String] { hooks.take().filter { $0.0 == "attention-resolved" }.map { string($0.1["dialogId"]) }.filter { !$0.isEmpty } }
        let one = try ask("one"), two = try ask("two")
        XCTAssertTrue(one.hasPrefix("dialog.") && two.hasPrefix("dialog.")); XCTAssertNotEqual(one, two)
        hooks.fire("ui.render", ["props": ["tool": "Bash", "input": input, "tool_use_id": "t1"]]); hooks.elapse()
        XCTAssertFalse(hooks.take().contains { $0.0 == "dialog" }, "It has a card already")
        hooks.release("t3"); hooks.fire("tool.run", ["tool_use_id": "t1"])
        XCTAssertEqual(closed(), [])
        hooks.release("two", result: [:]); hooks.release("dialog " + two, result: ["answer": ["decision": "allow_once"]])
        XCTAssertEqual(string(object(hooks.outcome("two")?["decision"])["behavior"]), "allow"); XCTAssertNil(hooks.outcome("one"))
        XCTAssertEqual(closed(), [two])
        // Neither waits any more.
        hooks.fire("tool.run", ["tool_use_id": "t2"])
        XCTAssertEqual(closed(), [one])
        // Another hook decides: the card goes at once, not with the call.
        for call in ["t4", "t5"] { hooks.run("tool.call", ["tool": "Bash", "tool_use_id": call, "command": "make"], key: call) }
        let three = try ask("three")
        hooks.release("three", result: ["decision": ["behavior": "allow"]])
        XCTAssertEqual(closed(), [three]); XCTAssertEqual(hooks.failures, [])
    }
    /// A call that asks again isn't taken for an equal one that waits too, and one that runs already is out of the question.
    @MainActor func testPluginKeepsACallsSecondApprovalFromAnEqualCall() throws {
        let hooks = Hooks()
        func call(_ id: String) { hooks.run("tool.call", ["tool": "Bash", "tool_use_id": id, "command": "make"], key: id) }
        func ask(_ key: String) throws -> String {
            _ = hooks.take()
            hooks.run("classic.PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make"]], key: key)
            return string(try XCTUnwrap(hooks.take().first { $0.0 == "dialog" }).1["dialogId"])
        }
        func closed() -> Set<String> { Set(hooks.take().filter { $0.0 == "attention-resolved" }.map { string($0.1["dialogId"]) }.filter { !$0.isEmpty }) }
        call("a"); let first = try ask("one"); XCTAssertTrue(first.hasPrefix("a."))
        call("b"); let second = try ask("two"); XCTAssertTrue(second.hasPrefix("dialog."), "It may be either's")
        hooks.release("b"); XCTAssertEqual(closed(), [], "The first call may still wait for it")
        hooks.fire("tool.run", ["tool_use_id": "a"]); XCTAssertEqual(closed(), [first, second])
        // The first one runs for long; the next approval is the other's.
        call("c"); let third = try ask("three"); XCTAssertTrue(third.hasPrefix("c."))
        hooks.fire("tool.run", ["tool_use_id": "c"]); XCTAssertEqual(closed(), [third]); XCTAssertEqual(hooks.failures, [])
    }
    /// A call asks again after its first approval was answered in the terminal: the first card goes.
    @MainActor func testPluginClosesACallsEarlierApproval() throws {
        let hooks = Hooks()
        hooks.run("tool.call", ["tool": "Bash", "tool_use_id": "t1", "command": "make"], key: "call")
        func ask(_ key: String) throws -> [(String, Object)] {
            _ = hooks.take()
            hooks.run("classic.PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "make"]], key: key)
            return hooks.take()
        }
        let first = string(try XCTUnwrap(try ask("one").first { $0.0 == "dialog" }).1["dialogId"]), sent = try ask("two")
        XCTAssertTrue(sent.contains { $0.0 == "attention-resolved" && string($0.1["dialogId"]) == first })
        let second = string(try XCTUnwrap(sent.first { $0.0 == "dialog" }).1["dialogId"])
        XCTAssertTrue(second.hasPrefix("t1.")); XCTAssertNotEqual(first, second)
    }
    /// ymux missed that a subagent's approval is over. No turn's end takes it from ymux, so the heartbeat says it again.
    @MainActor func testPluginSaysAgainWhatYmuxMissed() {
        let hooks = Hooks()
        hooks.run("tool.call", ["tool": "Bash", "tool_use_id": "t1", "agentId": "a", "command": "ls"], key: "call")
        hooks.context.evaluateScript("failing = ['dialog']")
        hooks.fire("ui.render", ["props": ["tool": "Bash", "input": ["command": "ls"], "tool_use_id": "t1"]]); hooks.elapse()
        let id = string(hooks.take().last { $0.0 == "dialog" }?.1["dialogId"]); XCTAssertFalse(id.isEmpty)
        hooks.context.evaluateScript("failing = []; poll($)")
        XCTAssertEqual(hooks.take().filter { $0.0 == "dialog" }.map { string($0.1["dialogId"]) }, [id], "The card itself")
        hooks.context.evaluateScript("failing = ['attention-resolved']")
        hooks.release("call", result: ["result": "done"]); _ = hooks.take()
        hooks.context.evaluateScript("failing = []; poll($)")
        XCTAssertEqual(hooks.take().filter { $0.0 == "attention-resolved" }.map { string($0.1["dialogId"]) }, [id])
        hooks.context.evaluateScript("poll($)")
        XCTAssertFalse(hooks.take().contains { $0.0 == "attention-resolved" || $0.0 == "dialog" }); XCTAssertEqual(hooks.failures, [])
    }
    @MainActor func testPluginFallsBackWhenYmuxDoesNotAnswer() {
        let hooks = Hooks()
        hooks.context.evaluateScript("failing = ['dialog']")
        hooks.run("tool.call", ["tool": "Bash", "tool_use_id": "t1", "command": "ls"], key: "call")
        hooks.run("classic.PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "ls"]], key: "ask")
        hooks.release("ask", result: [:])
        XCTAssertEqual(hooks.failures, [])
        XCTAssertNotNil(hooks.outcome("ask")); XCTAssertNil(hooks.outcome("ask")?["decision"], "The terminal's dialog stays")
    }
    #endif
}
