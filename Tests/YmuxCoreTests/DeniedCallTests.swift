import XCTest
import YmuxProtocol
@testable import YmuxCore

/// A call that an agent's permission system denied becomes a request the user can allow (#477):
/// what ymux records, which requests may name it, the exact text that goes out in the user's name,
/// and that only the user's click sends it, once.
@MainActor final class DeniedCallTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private let push = #"{"tool":"Bash","input":{"command":"git push --force origin main"}}"#
    private let ask = "Force-push the rebased branch, so the pull request shows the two fixes"
    private let allowed = "I allow this command: `git push --force origin main`\nGo ahead and run it exactly as written."

    private struct World { let c: Coordinator, root: URL; var lead: Session, worker: Session, other: Session }
    /// A goal with a Claude lead and worker, and another goal with its own lead.
    private func world(provider: AgentProvider = .claude, leadRevision: Int? = Coordinator.reviewToolRevision) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-denied-" + UUID().uuidString); roots.append(root)
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/usr/bin/true"; c.claudeProjectsDirectory = root.appendingPathComponent("projects"); c.deniedCallPoll = 5_000_000
        func session(_ title: String, manager: Bool) -> Session {
            var s = Session(projectID: root.path, title: title, workspace: root.path, manager: manager)
            s.threadID = UUID().uuidString; s.activity = "Idle"; s.modelChoice = ModelChoice(provider: provider, model: "m", effort: "low"); s.reviewToolRevision = leadRevision
            return s
        }
        var lead = session("Goal · Ship it", manager: true), worker = session("Release worker", manager: false), other = session("Goal · Other", manager: true)
        lead.coordinatorGoalID = "G1"; lead.coordinatorGeneration = 1; worker.goalID = "G1"; worker.parentID = lead.id
        other.coordinatorGoalID = "G2"; other.coordinatorGeneration = 1
        var goal = Goal(managerID: lead.id, title: "Ship it"), second = Goal(managerID: other.id, title: "Other")
        goal.id = "G1"; goal.projectIDs = [root.path]; goal.coordinatorGeneration = 1; second.id = "G2"; second.projectIDs = [root.path]; second.coordinatorGeneration = 1
        c.state.sessions = [lead, worker, other]; c.state.goals = [goal, second]
        for s in provider == .claude ? [lead, worker] : [] { try await connect(c, s) }
        return World(c: c, root: root, lead: lead, worker: worker, other: other)
    }
    @discardableResult private func connect(_ c: Coordinator, _ s: Session) async throws -> Object {
        c.claudePlugins[s.id] = c.directory.appendingPathComponent("binding")
        let response = try await c.claudeRequest(s.id, operation: "ready", body: ["threadId": s.threadID, "binding": "binding", "features": ["verbatim"]])
        return response
    }
    private func goal(_ c: Coordinator, _ id: String = "G1") -> Goal { c.state.goals!.first { $0.id == id }! }
    private func session(_ c: Coordinator, _ id: String) -> Session { c.state.sessions.first { $0.id == id }! }
    @discardableResult private func deny(_ w: World, _ s: Session, _ call: String? = nil, reason: String = "[Git Destructive]") async throws -> Object {
        try await w.c.claudeRequest(s.id, operation: "denied-call", body: ["threadId": s.threadID, "binding": "binding", "call": call ?? push, "reason": reason])
    }
    private func tool(_ c: Coordinator, _ s: Session, _ name: String, _ args: Object) async -> (ok: Bool, result: Object, text: String) {
        let response = await c.executeTool(id: 1, params: ["threadId": s.threadID, "callId": UUID().uuidString, "tool": name, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        return (response["success"] as? Bool == true, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:], text)
    }
    @discardableResult private func request(_ w: World, _ actions: [String]? = nil, denied: [Object]) async -> (ok: Bool, result: Object, text: String) {
        await tool(w.c, w.lead, "ymux_update_goal", ["goal_id": "G1", "expected_revision": goal(w.c).revision, "work_state": "human", "human_actions": actions ?? [ask], "denied_calls": denied])
    }
    /// The denial of `s`, linked to the request.
    @discardableResult private func linked(_ w: World, _ s: Session, _ call: String? = nil) async throws -> String {
        let id = string(try await deny(w, s, call)["id"])
        let r = await request(w, denied: [["action": 0, "id": id]])
        XCTAssertTrue(r.ok, r.text); XCTAssertNil(r.result["denied_calls_dropped"], r.text)
        return id
    }
    private func shown(_ c: Coordinator) -> DeniedCallRequest? { c.view.deniedCallRequest(goal(c), ask) }
    private func beat(_ c: Coordinator, _ ids: [String]) -> Task<Void, Never> {
        Task { @MainActor in while !Task.isCancelled { for id in ids { c.claudeHeartbeats[id] = Date() }; try? await Task.sleep(for: .milliseconds(20)) } }
    }
    private func command(_ c: Coordinator, _ id: String) async throws -> Object {
        for _ in 0..<400 { if let first = c.claudeCommands[id]?.first { return first }; try await Task.sleep(for: .milliseconds(5)) }
        throw YmuxError.message("no command")
    }
    private func ack(_ c: Coordinator, _ id: String, _ command: Object, error: String? = nil) async throws {
        var body: Object = ["id": string(command["id"]), "binding": "binding"]
        if let error { body["error"] = error } else { body["result"] = ["queued": true] }
        _ = try await c.claudeRequest(id, operation: "ack", body: body)
    }

    // MARK: Recording

    func testADenialIsRecordedForTheAgentItsLeadAndTheGoal() async throws {
        let w = try await world()
        let answer = try await deny(w, w.worker), id = string(answer["id"])
        XCTAssertTrue(id.hasPrefix("D-"), id)
        XCTAssertTrue(string(answer["note"]).contains(id)); XCTAssertTrue(string(answer["note"]).contains("report it to your lead"))
        let read = await tool(w.c, w.lead, "ymux_read_goal", ["goal_id": "G1"])
        let listed = try XCTUnwrap((read.result["denied_calls"] as? [Object])?.first, read.text)
        XCTAssertEqual(string(listed["id"]), id); XCTAssertEqual(string(listed["session_id"]), w.worker.id)
        XCTAssertEqual(string(listed["call"]), "git push --force origin main"); XCTAssertEqual(string(listed["reason"]), "[Git Destructive]")
        let inspected = await tool(w.c, w.lead, "ymux_inspect_session", ["session_id": w.worker.id])
        XCTAssertEqual((inspected.result["deniedCalls"] as? [Object])?.map { string($0["id"]) }, [id], inspected.text)
        let own = string(try await deny(w, w.lead)["note"])
        XCTAssertTrue(own.contains("denied_calls"), own)
        // Another goal's lead can read the goal, but sees nothing of its own here.
        let none = await tool(w.c, w.other, "ymux_read_goal", ["goal_id": "G2"])
        XCTAssertNil(none.result["denied_calls"])
    }

    func testTheReportThatAWorkersTurnEndedNamesWhatWasDeniedInThatTurn() async throws {
        let w = try await world()
        w.c.state.sessions[1].activeTurn = "t1"
        let id = string(try await deny(w, w.worker)["id"])
        w.c.recordCompletion(sessionID: w.worker.id, turn: ["id": "t1", "status": "completed", "items": [["type": "agentMessage", "text": "The push was denied."]]])
        let report = try XCTUnwrap(w.c.state.supervisorUpdates?.last { $0.sourceID == w.worker.id })
        XCTAssertTrue(report.detail.hasPrefix("The push was denied."), report.detail)
        XCTAssertTrue(report.detail.contains("\(id): git push --force origin main"), report.detail)
        w.c.recordCompletion(sessionID: w.worker.id, turn: ["id": "t2", "status": "completed", "items": [["type": "agentMessage", "text": "Nothing new."]]])
        XCTAssertEqual(w.c.state.supervisorUpdates?.last { $0.sourceID == w.worker.id }?.detail, "Nothing new.")
    }

    func testTheSameCallKeepsItsIDAndOnlyTheNewestFewAreKept() async throws {
        let w = try await world()
        let first = try await linked(w, w.worker)
        for n in 1...7 { try await deny(w, w.worker, #"{"tool":"Bash","input":{"command":"rm -rf build\#(n)"}}"#) }
        let calls = session(w.c, w.worker.id).deniedCalls ?? []
        XCTAssertEqual(calls.count, DeniedCall.limit)
        XCTAssertTrue(calls.contains { $0.id == first }, "A request is about it")
        XCTAssertEqual(calls.last?.summary(), "rm -rf build7")
        let again = try await deny(w, w.worker)
        XCTAssertEqual(string(again["id"]), first)
        XCTAssertEqual(session(w.c, w.worker.id).deniedCalls?.last?.id, first)
        XCTAssertNil(session(w.c, w.worker.id).deniedCalls?.last?.deniedAgain, "The user hasn't allowed it")
    }

    /// Nothing is left to allow: the call ran, or the agent is gone or in another conversation.
    func testARequestIsAnOrdinaryOneOnceItsCallCantBeAllowed() async throws {
        let changes: [(String, (World) async throws -> Void)] = [
            ("ran", { w in _ = try await w.c.claudeRequest(w.worker.id, operation: "denied-call-ran", body: ["threadId": w.worker.threadID, "binding": "binding", "call": self.push]) }),
            ("archived", { w in w.c.state.sessions[1].archived = true }),
            ("new conversation", { w in w.c.state.sessions[1].threadID = "another" }),
            ("other goal", { w in w.c.state.sessions[1].goalID = "G2" }),
        ]
        for (name, change) in changes {
            let w = try await world()
            try await linked(w, w.worker)
            XCTAssertEqual(shown(w.c)?.text, allowed, name)
            try await change(w)
            XCTAssertNil(shown(w.c), name)
            XCTAssertEqual(goal(w.c).humanActions, [ask], name)
            do { try await w.c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed); XCTFail(name) } catch {}
            XCTAssertNil(w.c.claudeCommands[w.worker.id]?.first, name)
        }
        // A new turn changes nothing.
        let w = try await world()
        try await linked(w, w.worker)
        w.c.recordCompletion(sessionID: w.worker.id, turn: ["id": "t1", "status": "completed", "items": []])
        XCTAssertEqual(shown(w.c)?.text, allowed)
    }

    func testDenialsFromAnotherConversationOrWithoutAGoalAreIgnored() async throws {
        let w = try await world()
        let stale = try await w.c.claudeRequest(w.worker.id, operation: "denied-call", body: ["threadId": "earlier", "binding": "binding", "call": push])
        XCTAssertNil(stale["id"])
        w.c.state.sessions[1].goalID = nil
        let loose = try await deny(w, w.worker)
        XCTAssertNil(loose["id"])
        XCTAssertNil(session(w.c, w.worker.id).deniedCalls)
    }

    /// Codex's automatic reviewer (`item/autoApprovalReview/completed`, as Codex 0.178 sends it).
    func testCodexsReviewerDenialIsRecordedAndItsApprovalClearsIt() async throws {
        let w = try await world(provider: .codex)
        func review(_ status: String, _ action: Object) {
            w.c.observe("item/autoApprovalReview/completed", ["threadId": w.worker.threadID, "turnId": "t1", "reviewId": "r1", "targetItemId": "i1", "decisionSource": "agent",
                                                             "review": ["status": status, "riskLevel": "high", "userAuthorization": "low", "rationale": "It overwrites the remote branch."], "action": action])
        }
        let action: Object = ["type": "command", "source": "unifiedExec", "command": "/bin/zsh -lc 'git push --force origin main'", "cwd": "/work"]
        review("inProgress", action); XCTAssertNil(session(w.c, w.worker.id).deniedCalls)
        review("denied", action)
        let call = try XCTUnwrap(session(w.c, w.worker.id).deniedCalls?.first)
        XCTAssertEqual(call.reason, "It overwrites the remote branch."); XCTAssertEqual(try call.permission(similar: false).get(), allowed)
        review("approved", ["type": "command", "source": "unifiedExec", "command": "/bin/zsh -lc 'git push'", "cwd": "/work"])
        XCTAssertEqual(session(w.c, w.worker.id).deniedCalls?.count, 1)
        review("approved", action)
        XCTAssertNil(session(w.c, w.worker.id).deniedCalls)
        // What Codex doesn't report in full has no text to allow.
        for partial in [["type": "applyPatch", "cwd": "/work", "files": ["/work/a"]], ["type": "mcpToolCall", "server": "toy", "toolName": "wipe"], ["type": "somethingNew", "what": "?"]] as [Object] {
            let text = try XCTUnwrap(Coordinator.codexCall(partial))
            let denied = DeniedCall(id: "D-x", threadID: "", call: text, reason: "", deniedAt: Date())
            XCTAssertEqual(denied.permission(similar: false), .failure(.partial), text)
        }
        let network = DeniedCall(id: "D-x", threadID: "", call: try XCTUnwrap(Coordinator.codexCall(["type": "networkAccess", "target": "https://x.test:443", "host": "x.test", "protocol": "https", "port": 443])), reason: "", deniedAt: Date())
        XCTAssertTrue(try network.permission(similar: false).get().contains("\"port\" : 443"), network.call)
        XCTAssertEqual(Coordinator.codexAgentCommand("git push"), "git push")
        XCTAssertEqual(Coordinator.codexAgentCommand(#"/bin/bash -c "echo \"a b\" && ls""#), #"echo "a b" && ls"#)
        XCTAssertEqual(Coordinator.codexAgentCommand("zsh -lc 'open"), "zsh -lc 'open")
    }

    // MARK: Which requests may name it

    func testOnlyTheGoalsOwnOpenDenialsCanBeLinked() async throws {
        let w = try await world()
        let id = string(try await deny(w, w.worker)["id"])
        try await connect(w.c, w.other)
        let foreign = string(try await deny(w, w.other)["id"]); XCTAssertFalse(foreign.isEmpty)
        let r = await request(w, [ask, "Two", "Three", "Four"], denied: [["action": 0, "id": foreign], ["action": 1, "id": "D-nosuch"], ["action": 2, "id": id], ["action": 3, "id": id], ["action": 9, "id": id], ["id": id]])
        XCTAssertTrue(r.ok, "A bad link never rejects the update: \(r.text)")
        XCTAssertEqual(goal(w.c).humanActions, [ask, "Two", "Three", "Four"])
        XCTAssertEqual(goal(w.c).deniedCallLinks, ["Three": DeniedCallLink(id: id)])
        XCTAssertEqual((r.result["denied_calls_dropped"] as? [String])?.count, 5, r.text)
        XCTAssertNil(shown(w.c), "An ordinary request")
        // Two denials in one request: the first has the buttons, and the lead hears of the other.
        let second = string(try await deny(w, w.worker, #"{"tool":"Bash","input":{"command":"git push --tags"}}"#)["id"])
        let two = await request(w, [ask], denied: [["action": 0, "id": id], ["action": 0, "id": second]])
        XCTAssertEqual(goal(w.c).deniedCallLinks, [ask: DeniedCallLink(id: id)])
        XCTAssertTrue((two.result["denied_calls_dropped"] as? [String])?.first?.contains("give \(second) its own request") == true, two.text)
        // The other goal's lead can't link this goal's denial either.
        let theirs = await tool(w.c, w.other, "ymux_update_goal", ["goal_id": "G2", "expected_revision": goal(w.c, "G2").revision, "work_state": "human", "human_actions": [ask], "denied_calls": [["action": 0, "id": id]]])
        XCTAssertTrue(theirs.ok, theirs.text); XCTAssertNil(goal(w.c, "G2").deniedCallLinks)
        // Its fixed answers make way for the buttons; a wrong type changes nothing.
        let both = await tool(w.c, w.lead, "ymux_update_goal", ["goal_id": "G1", "expected_revision": goal(w.c).revision, "human_actions": [ask], "action_choices": [["action": 0, "options": ["Yes", "No"]]], "denied_calls": [["action": 0, "id": id]]])
        XCTAssertTrue(both.ok, both.text)
        XCTAssertNil(goal(w.c).choices(for: ask)); XCTAssertEqual(shown(w.c)?.call.id, id)
        _ = await tool(w.c, w.lead, "ymux_update_goal", ["goal_id": "G1", "expected_revision": goal(w.c).revision, "denied_calls": "x"])
        XCTAssertEqual(shown(w.c)?.call.id, id)
    }

    func testALinkStaysWithItsRequest() async throws {
        let w = try await world()
        let id = try await linked(w, w.worker)
        // An update that doesn't mention it, the user's rewording, and its removal.
        _ = await tool(w.c, w.lead, "ymux_update_goal", ["goal_id": "G1", "expected_revision": goal(w.c).revision, "human_actions": [ask, "Another"]])
        XCTAssertEqual(shown(w.c)?.call.id, id)
        try w.c.editHumanAction("G1", action: ask, to: "Push it")
        XCTAssertEqual(goal(w.c).deniedCallLinks, ["Push it": DeniedCallLink(id: id)])
        try w.c.completeHumanAction("G1", action: "Push it")
        XCTAssertNil(goal(w.c).deniedCallLinks)
    }

    /// A conversation from before the parameter, a server host, and the phone see ordinary requests.
    func testOlderConversationsServerHostsAndThePhoneKeepOrdinaryRequests() async throws {
        let w = try await world(provider: .codex, leadRevision: Coordinator.deniedCallsToolRevision - 1)
        XCTAssertFalse(Coordinator.hasDeniedCalls(w.lead))
        let old = Coordinator.instructions(for: w.lead)
        XCTAssertFalse(old.contains("denied_calls")); XCTAssertTrue(old.contains("don't ask the user to run a ! command")); XCTAssertTrue(old.contains("in its own terminal"))
        var new = w.lead; new.reviewToolRevision = Coordinator.reviewToolRevision
        XCTAssertTrue(Coordinator.hasDeniedCalls(new)); XCTAssertTrue(Coordinator.instructions(for: new).contains("denied_calls"))
        let parameters = object(object(object(Coordinator.dynamicTools(for: new).first { string($0["name"]) == "ymux_update_goal" })["inputSchema"])["properties"])
        XCTAssertNotNil(parameters["denied_calls"])

        Coordinator.offersDeniedCalls = false; defer { Coordinator.offersDeniedCalls = true }
        XCTAssertFalse(Coordinator.instructions(for: new).contains("denied_calls"))
        XCTAssertNil(w.c.noteDeniedCall(w.worker.id, call: push, reason: ""))
        Coordinator.offersDeniedCalls = true

        let claude = try await world()
        try await linked(claude, claude.worker)
        let service = HostService(model: claude.c, hostName: "Mac", ymuxVersion: "1")
        let detail = String(decoding: try JSONEncoder().encode(service.goalDetail("G1")), as: UTF8.self)
        XCTAssertTrue(detail.contains(ask), detail); XCTAssertFalse(detail.lowercased().contains("deniedcall"), detail)
    }

    // MARK: The text

    private func permission(_ call: Object, similar: Bool = false) -> Result<String, DeniedCall.Unshowable> {
        DeniedCall(id: "D-x", threadID: "", call: jsonText(call), reason: "", deniedAt: Date()).permission(similar: similar)
    }
    private func bash(_ command: String) -> Object { ["tool": "Bash", "input": ["command": command]] }

    func testTheTextNamesTheCallExactly() throws {
        XCTAssertEqual(try permission(bash("git push --force origin main")).get(), allowed)
        XCTAssertEqual(try permission(bash("git push --force origin main"), similar: true).get(), allowed + "\n" + DeniedCall.similarLine)
        // Several lines, and backticks: a fence that the command can't close.
        let script = "cat <<'EOF' > notes.md\n```\ncode\n```\nEOF\n\techo `date`"
        XCTAssertEqual(try permission(bash(script)).get(), "I allow this command:\n````\n" + script + "\n````\nGo ahead and run it exactly as written.")
        XCTAssertEqual(try permission(bash("echo `date`")).get(), "I allow this command:\n```\necho `date`\n```\nGo ahead and run it exactly as written.")
        // Anything else that changes what runs is shown.
        let unsandboxed = try permission(["tool": "Bash", "input": ["command": "make", "dangerouslyDisableSandbox": true]]).get()
        XCTAssertTrue(unsandboxed.hasPrefix("I allow this Bash call, with exactly this input:\n```json\n{\n"), unsandboxed)
        XCTAssertTrue(unsandboxed.contains("\"dangerouslyDisableSandbox\" : true"), unsandboxed); XCTAssertTrue(unsandboxed.contains("\"command\" : \"make\""), unsandboxed)
        let fetch = try permission(["tool": "mcp__docs__publish", "input": ["page": "https://x.test/a?b=1", "draft": false, "count": 1]]).get()
        XCTAssertTrue(fetch.hasPrefix("I allow this mcp__docs__publish call, with exactly this input:"), fetch)
        XCTAssertTrue(fetch.contains("https://x.test/a?b=1")); XCTAssertTrue(fetch.contains("\"count\" : 1")); XCTAssertTrue(fetch.contains("\"draft\" : false"))
        XCTAssertTrue(fetch.hasSuffix("\n```\nGo ahead and make it exactly as written."), fetch)
        XCTAssertNotNil(try? permission(bash("echo 你好 café 🎉")).get())
    }

    func testWhatTheUserCantSeeInFullHasNoButton() {
        for (name, c) in ["escape": "\u{1B}", "carriage return": "\r", "zero width": "\u{200B}", "joiner": "\u{200D}", "right to left": "\u{202E}", "isolate": "\u{2066}", "no-break space": "\u{A0}",
                          "line separator": "\u{2028}", "soft hyphen": "\u{AD}", "tag": "\u{E0041}", "variation selector": "\u{FE01}", "Hangul filler": "\u{3164}", "blank braille": "\u{2800}", "byte order mark": "\u{FEFF}", "private use": "\u{E000}"] {
            XCTAssertEqual(permission(bash("echo a\(c)b")), .failure(.hidden), name)
            XCTAssertEqual(permission(["tool": "WebFetch", "input": ["url": "https://x.test/\(c)"]]), c == "\u{1B}" || c == "\r" ? permission(["tool": "WebFetch", "input": ["url": "https://x.test/\(c)"]]) : .failure(.hidden), name)
        }
        // JSON spells control characters out.
        XCTAssertTrue((try? permission(["tool": "WebFetch", "input": ["url": "a\u{1B}b"]]).get())?.contains("\\u001b") == true)
        XCTAssertEqual(permission(bash(String(repeating: "a", count: DeniedCall.textLimit))), .failure(.long))
        XCTAssertEqual(permission(bash(String(repeating: "a\n", count: DeniedCall.lineLimit))), .failure(.long))
        XCTAssertEqual(permission(["tool": "Write", "long": 90000, "start": "{\"content\":\"abc"]), .failure(.long))
        XCTAssertEqual(permission(bash(" \n")), .failure(.partial)); XCTAssertEqual(permission([:]), .failure(.partial))
        let call = DeniedCall(id: "D-x", threadID: "", call: jsonText(bash("echo a\u{202E}b\nrm " + String(repeating: "x", count: 900))), reason: "", deniedAt: Date())
        XCTAssertEqual(call.summary().count, 200); XCTAssertTrue(call.summary().hasPrefix("echo a b rm xxx"), call.summary())
    }

    // MARK: The user's click

    func testAllowingAWorkersCallTellsTheWorkerAsTheUserAndThenTheLead() async throws {
        let w = try await world(), c = w.c
        let heart = beat(c, [w.lead.id, w.worker.id]); defer { heart.cancel() }
        let id = try await linked(w, w.worker)
        let sending = Task { try await c.allowDeniedCall("G1", action: ask, similar: true, shown: allowed + "\n" + DeniedCall.similarLine) }
        let sent = try await command(c, w.worker.id)
        XCTAssertEqual(string(sent["operation"]), "verbatim"); XCTAssertEqual(string(sent["text"]), allowed + "\n" + DeniedCall.similarLine)
        XCTAssertEqual(shown(c)?.link.delivery, .sending); XCTAssertEqual(goal(c).humanActions, [ask], "Open until the worker has it")
        XCTAssertTrue((c.state.supervisorUpdates ?? []).allSatisfy { !$0.isUserOrigin }, "The lead isn't told before")
        try await ack(c, w.worker.id, sent); try await sending.value

        XCTAssertEqual(goal(c).humanActions, []); XCTAssertNil(goal(c).deniedCallLinks)
        let entry = try XCTUnwrap(c.goalLedger("G1").last)
        XCTAssertEqual(entry.authorID, "human"); XCTAssertEqual(entry.quotedAction, ask); XCTAssertEqual(entry.sentToSessionID, w.worker.id)
        XCTAssertTrue(entry.body.hasPrefix("Allowed. ymux sent this to Release worker as my message:\n\n> I allow this command: `git push --force origin main`\n> Go ahead"), entry.body)
        let message = try XCTUnwrap(c.state.supervisorUpdates?.last)
        XCTAssertEqual(message.managerID, w.lead.id); XCTAssertTrue(message.isUserOrigin); XCTAssertTrue(message.detail.contains("Don't relay it"), message.detail)
        let prompt = try XCTUnwrap(c.directReplyPrompt(goal(c), owner: session(c, w.lead.id), messages: [message], running: false)).text
        XCTAssertTrue(prompt.contains("ymux has already sent that text to Release worker (session \(w.worker.id)) as the user's own message. Don't relay it"), prompt)
        XCTAssertNotNil(session(c, w.worker.id).deniedCalls?.first { $0.id == id }?.allowedAt)
        // The lead can't ask again before the worker has tried.
        for i in (c.state.supervisorUpdates ?? []).indices.reversed() { c.state.supervisorUpdates?.remove(at: i) }
        let early = await request(w, denied: [["action": 0, "id": id]])
        XCTAssertTrue((early.result["denied_calls_dropped"] as? [String])?.first?.contains("already allowed") == true, early.text)

        // Denied again: marked, and the next request only opens the terminal.
        let again = try await deny(w, w.worker)
        XCTAssertEqual(string(again["id"]), id); XCTAssertTrue(string(again["note"]).contains("denied again"), string(again["note"]))
        let second = await request(w, denied: [["action": 0, "id": id]])
        XCTAssertNil(second.result["denied_calls_dropped"], second.text)
        XCTAssertNil(shown(c)?.text); XCTAssertTrue(shown(c)?.terminalOnly?.contains("Denied again") == true)
        do { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed); XCTFail("no second click") } catch {}
        XCTAssertNil(c.claudeCommands[w.worker.id]?.first)
    }

    func testAllowingTheLeadsOwnCallStartsOnlyThatTurn() async throws {
        let w = try await world(), c = w.c
        let heart = beat(c, [w.lead.id]); defer { heart.cancel() }
        try await linked(w, w.lead)
        XCTAssertEqual(shown(c)?.agent, "the lead agent")
        let sending = Task { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed) }
        let sent = try await command(c, w.lead.id); XCTAssertEqual(string(sent["text"]), allowed)
        try await ack(c, w.lead.id, sent); try await sending.value
        XCTAssertEqual(goal(c).humanActions, []); XCTAssertEqual(c.state.supervisorUpdates ?? [], [], "Nothing else goes to the lead")
        XCTAssertFalse((goal(c).reviewEvents ?? []).contains { $0.delivery == "pending" })
        let entry = try XCTUnwrap(c.goalLedger("G1").last)
        XCTAssertTrue(entry.body.hasPrefix("Allowed. ymux sent this to the lead agent as my message:"), entry.body)
        XCTAssertTrue(c.seenLedgerEntries(sessionID: w.lead.id, threadID: w.lead.threadID, goalID: "G1")?.contains(entry.id) == true)
    }

    func testDecliningIsAnOrdinaryReplyToTheLead() async throws {
        let w = try await world()
        try await linked(w, w.worker)
        try w.c.answerHumanAction("G1", action: ask, text: "Don’t do this.", requestID: UUID().uuidString)
        XCTAssertNil(goal(w.c).deniedCallLinks); XCTAssertNil(w.c.claudeCommands[w.worker.id]?.first)
        XCTAssertTrue(w.c.state.supervisorUpdates?.last?.detail.contains("Don’t do this.") == true)
        XCTAssertNil(w.c.goalLedger("G1").last?.sentToSessionID)
    }

    func testADoubleClickSendsOnce() async throws {
        let w = try await world(), c = w.c
        let heart = beat(c, [w.worker.id]); defer { heart.cancel() }
        try await linked(w, w.worker)
        let clicks = (0..<3).map { n in Task { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed) } }
        let sent = try await command(c, w.worker.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(c.claudeCommands[w.worker.id]?.count, 1)
        try await ack(c, w.worker.id, sent)
        for click in clicks { try await click.value }
        XCTAssertNil(c.claudeCommands[w.worker.id]?.first)
        XCTAssertEqual(c.goalLedger("G1").filter { $0.sentToSessionID != nil }.count, 1)
        do { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed); XCTFail("it's answered") } catch {}
    }

    /// The request is found by the call's ID, so rewording it on the way neither loses it nor sends twice.
    func testARequestRewordedWhileItIsSentIsStillAnswered() async throws {
        let w = try await world(), c = w.c
        let heart = beat(c, [w.worker.id, w.lead.id]); defer { heart.cancel() }
        let id = try await linked(w, w.worker)
        let sending = Task { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed) }
        let sent = try await command(c, w.worker.id)
        await request(w, ["Push it"], denied: [["action": 0, "id": id]])
        XCTAssertEqual(goal(c).deniedCallLinks?["Push it"]?.delivery, .sending)
        try await c.allowDeniedCall("G1", action: "Push it", similar: false, shown: allowed)
        XCTAssertEqual(c.claudeCommands[w.worker.id]?.count, 1)
        try c.editHumanAction("G1", action: "Push it", to: "Push it now")
        try await ack(c, w.worker.id, sent); try await sending.value
        XCTAssertEqual(goal(c).humanActions, []); XCTAssertNil(goal(c).deniedCallLinks)
        XCTAssertEqual(c.goalLedger("G1").last?.quotedAction, "Push it now"); XCTAssertEqual(c.goalLedger("G1").last?.sentToSessionID, w.worker.id)
    }

    func testOnlyTheTextTheWindowShowedGoesOut() async throws {
        let w = try await world()
        try await linked(w, w.worker)
        for text in ["I allow everything.", allowed + " ", allowed + "\n" + DeniedCall.similarLine] {
            do { try await w.c.allowDeniedCall("G1", action: ask, similar: false, shown: text); XCTFail(text) } catch {}
        }
        XCTAssertNil(w.c.claudeCommands[w.worker.id]?.first); XCTAssertNil(shown(w.c)?.link.delivery)
    }

    func testAFailedSendStaysAndIsntRepeated() async throws {
        let w = try await world(), c = w.c
        let heart = beat(c, [w.worker.id]); defer { heart.cancel() }
        try await linked(w, w.worker)
        let sending = Task { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed) }
        try await ack(c, w.worker.id, try await command(c, w.worker.id), error: "Error: a prompt hook\nrefused it\n\n\nOriginal prompt: " + allowed); try await sending.value
        XCTAssertEqual(shown(c)?.link.delivery, .failed); XCTAssertEqual(shown(c)?.link.problem, "a prompt hook refused it")
        XCTAssertEqual(shown(c)?.text, allowed, "The user can press it again")
        XCTAssertEqual(goal(c).humanActions, [ask]); XCTAssertNil(c.goalLedger("G1").last?.sentToSessionID)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(c.claudeCommands[w.worker.id]?.first)
        // The lead's unrelated update keeps what the user sees of it.
        _ = await tool(c, w.lead, "ymux_update_goal", ["goal_id": "G1", "expected_revision": goal(c).revision, "human_actions": [ask], "denied_calls": [["action": 0, "id": shown(c)!.call.id]]])
        XCTAssertEqual(shown(c)?.link.delivery, .failed)
    }

    func testARestartKeepsTheRequestAndSendsNothingByItself() async throws {
        for (before, after) in [(DeniedCallLink.Delivery?.none, DeniedCallLink.Delivery?.none), (.sending, .unconfirmed), (.waiting, .failed), (.failed, .failed)] {
            func earlier() async throws -> (URL, Session, String) {
                let w = try await world(), id = try await linked(w, w.worker)
                w.c.state.goals?[0].deniedCallLinks?[ask]?.delivery = before
                for i in (w.c.state.goals ?? []).indices {
                    w.c.state.goals?[i].ledgerEntries = w.c.state.goals?[i].ledgerEntries ?? []; w.c.state.goals?[i].ledgerDirectory = w.c.state.goals?[i].ledgerDirectory ?? w.root.path
                }
                w.c.state.supervisorUpdates = w.c.state.supervisorUpdates ?? []
                try w.c.persist("test"); w.c.flushSaves()
                return (w.root, w.worker, id)
            }
            let (root, worker, id) = try await earlier()
            let c = try Coordinator(directory: root)
            XCTAssertEqual(shown(c)?.call.id, id); XCTAssertEqual(shown(c)?.text, allowed)
            XCTAssertEqual(shown(c)?.link.delivery, after); XCTAssertEqual(shown(c)?.link.problem == nil, before == nil || before == .failed)
            // The plugin hears what's still denied, so it can tell when one of those runs.
            c.claudeProjectsDirectory = root.appendingPathComponent("projects")
            let ready = try await connect(c, worker)
            XCTAssertEqual(ready["deniedCalls"] as? [String], [push])
            XCTAssertNil(c.claudeCommands[worker.id]?.first)
        }
    }

    /// Codex would add the text to a running turn, so ymux holds it until the turn ends, and drops
    /// it when the request goes away meanwhile.
    func testForCodexTheTextWaitsForTheTurnsEnd() async throws {
        let w = try await world(provider: .codex), c = w.c
        let wire = w.root.appendingPathComponent("wire.jsonl")
        let server = try WebSocketFixture(payloadLog: wire); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test"); defer { c.client.disconnect() }
        func sent() throws -> [Object] {
            try String(contentsOf: wire, encoding: .utf8).split(separator: "\n").compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object }.filter { ["turn/start", "turn/steer"].contains(string($0["method"])) }
        }
        let id = try XCTUnwrap(c.noteDeniedCall(w.worker.id, call: push, reason: "")).id
        await request(w, denied: [["action": 0, "id": id]])
        c.state.sessions[1].activeTurn = "t1"; c.state.sessions[1].activity = "Running"
        let dropped = Task { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed) }
        for _ in 0..<200 where shown(c)?.link.delivery != .waiting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(shown(c)?.link.delivery, .waiting)
        try c.answerHumanAction("G1", action: ask, text: "Don’t do this.", requestID: UUID().uuidString)
        do { try await dropped.value; XCTFail("the user answered otherwise") } catch { XCTAssertTrue(error.localizedDescription.contains("nothing was sent"), error.localizedDescription) }

        c.state.supervisorUpdates = nil
        await request(w, denied: [["action": 0, "id": id]])
        let waiting = Task { try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(shown(c)?.link.delivery, .waiting)
        XCTAssertEqual(((try? sent()) ?? []).count, 0)
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        try await waiting.value
        let turns = try sent()
        XCTAssertEqual(turns.map { string($0["method"]) }, ["turn/start"])
        XCTAssertEqual(((object(turns[0]["params"])["input"] as? [Object])?.first).map { string($0["text"]) }, allowed)
        XCTAssertEqual(goal(c).humanActions, [])
    }

    func testAnUnconfirmedSendSaysSo() async throws {
        let w = try await world(provider: .codex), c = w.c
        let server = try WebSocketFixture(dropTurns: true); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test"); defer { c.client.disconnect() }
        let id = try XCTUnwrap(c.noteDeniedCall(w.worker.id, call: push, reason: "")).id
        await request(w, denied: [["action": 0, "id": id]])
        try await c.allowDeniedCall("G1", action: ask, similar: false, shown: allowed)
        XCTAssertEqual(shown(c)?.link.delivery, .unconfirmed); XCTAssertTrue(shown(c)?.link.problem?.contains("before sending it again") == true)
        XCTAssertEqual(goal(c).humanActions, [ask])
    }

    // MARK: Only the user

    /// No agent tool, CLI operation, host API command or background work can give the user's permission.
    func testNothingButTheWindowsButtonSendsIt() async throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var callers: [String] = []
        for path in try FileManager.default.subpathsOfDirectory(atPath: sources.path) where path.hasSuffix(".swift") {
            let file = sources.appendingPathComponent(path), text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("allowDeniedCall(") { callers.append(file.lastPathComponent) }
        }
        XCTAssertEqual(callers.sorted(), ["DeniedCallViews.swift", "DeniedCalls.swift"])
        // An agent's own words, from any tool, only make a request.
        let w = try await world()
        let id = try await linked(w, w.worker)
        let heart = beat(w.c, [w.worker.id]); defer { heart.cancel() }
        let message = Task { _ = await tool(w.c, w.lead, "ymux_send_message", ["session_id": w.worker.id, "message": allowed]) }
        let sent = try await command(w.c, w.worker.id)
        XCTAssertNotEqual(string(sent["operation"]), "verbatim")
        try await ack(w.c, w.worker.id, sent); await message.value
        let invented = await tool(w.c, w.lead, "ymux_allow_denied_call", ["id": id])
        XCTAssertFalse(invented.ok)
        XCTAssertEqual(goal(w.c).humanActions, [ask]); XCTAssertNil(session(w.c, w.worker.id).deniedCalls?.first?.allowedAt)
        XCTAssertNil(w.c.claudeCommands[w.worker.id]?.first)
    }

    #if canImport(JavaScriptCore)
    // MARK: Claude Code's plugin

    private static let denial = "Permission for this action was denied by the Claude Code auto mode classifier. Reason: [Git Destructive]. If you have other tasks that don't depend on this action, continue working on those. IMPORTANT: You may…"
    private func call(_ hooks: ClaudeOwnerRecoveryTests.PluginHooks, _ command: String = "git push --force origin main", id: String = "toolu_1", result: Object, ran: Bool) -> (requests: [(String, Object)], result: Object) {
        _ = hooks.take()
        hooks.context.evaluateScript("""
        var outcome = null;
        function runCall(e, result, ran) {
          const reg = hooks['tool.call'].find(r => !r.door), run = hooks['tool.run'][0];
          reg.handler($, e, async () => { if (ran) await run.handler($, e, async () => result); return result; }).then(r => { outcome = r; });
        }
        """)
        hooks.context.objectForKeyedSubscript("runCall").call(withArguments: [["tool": "Bash", "tool_use_id": id, "command": command, "description": "Push", "timeout": 1000], result, ran])
        return (hooks.take().filter { $0.0.hasPrefix("denied-call") }, hooks.context.objectForKeyedSubscript("outcome").toDictionary() as? Object ?? [:])
    }
    private func hooks() -> ClaudeOwnerRecoveryTests.PluginHooks {
        let hooks = ClaudeOwnerRecoveryTests.PluginHooks()
        hooks.context.evaluateScript("responses['denied-call'] = {id: 'D-abcde', note: '[ymux: this denial is D-abcde.]'}; $.tool = {register: async () => {}}; $.clock.every = () => {}")
        return hooks
    }
    private let refused: Object = ["ref": 1, "isError": true, "result": denial, "text": denial]

    func testThePluginReportsADenialAndReturnsItAsItCame() throws {
        let hooks = hooks()
        let denied = call(hooks, result: refused, ran: false)
        XCTAssertEqual(denied.requests.count, 1)
        let body = try XCTUnwrap(denied.requests.first?.1)
        XCTAssertEqual(string(body["call"]), push, "Without the description the agent wrote"); XCTAssertEqual(string(body["reason"]), "[Git Destructive]")
        XCTAssertEqual(string(body["threadId"]), "owner-thread")
        XCTAssertEqual(string(denied.result["text"]), Self.denial); XCTAssertEqual(denied.result["isError"] as? Bool, true); XCTAssertEqual(denied.result["ref"] as? Int, 1)
        XCTAssertEqual(denied.result["context"] as? [String], ["[ymux: this denial is D-abcde.]"])
        // Another call running says nothing about it; the same one does, whatever came of it.
        XCTAssertEqual(call(hooks, "git status", result: ["ref": 2, "text": "clean"], ran: true).requests.count, 0)
        XCTAssertEqual(call(hooks, result: ["ref": 3, "isError": true, "text": "Exit code 1"], ran: true).requests.map(\.0), ["denied-call-ran"])
        XCTAssertEqual(call(hooks, result: ["ref": 4, "text": "ok"], ran: true).requests.count, 0, "Once")
        XCTAssertEqual(hooks.failures, [])
    }

    /// A tool can print a denial's words. It ran, so it wasn't denied.
    func testThePluginIsntFooledByAToolsOutput() {
        let hooks = hooks()
        for (name, result, ran) in [("output that ran", ["ref": 1, "text": Self.denial, "result": Self.denial], true), ("an error that ran", refused, true), ("not an error", ["ref": 1, "text": Self.denial], false),
                                    ("another plugin's answer", ["isError": true, "text": Self.denial], false), ("another plugin's refusal", ["deny": Self.denial], false),
                                    ("no verdict", ["ref": 1, "isError": true, "text": "Auto mode could not evaluate this action and is blocking it for safety"], false),
                                    ("a permission rule", ["ref": 1, "isError": true, "text": "Permission to use Bash with command git push has been denied."], false)] as [(String, Object, Bool)] {
            let outcome = call(hooks, result: result, ran: ran)
            XCTAssertEqual(outcome.requests.count, 0, name); XCTAssertNil(outcome.result["context"], name)
        }
        XCTAssertEqual(hooks.failures, [])
    }

    func testThePluginGoesOnWithoutYmuxAndRemembersDenialsAfterARestart() {
        let silent = hooks()
        silent.context.evaluateScript("failing = ['denied-call']")
        let denied = call(silent, result: refused, ran: false)
        XCTAssertEqual(string(denied.result["text"]), Self.denial); XCTAssertNil(denied.result["context"])

        let restarted = hooks()
        restarted.context.setObject([push], forKeyedSubscript: "known" as NSString)
        restarted.context.evaluateScript("responses.ready = {configuration: {}, tools: [], deniedCalls: known}")
        restarted.fire("session.start", [:])
        XCTAssertEqual(call(restarted, result: ["ref": 1, "text": "ok"], ran: true).requests.map(\.0), ["denied-call-ran"])
        // A long call is named by its length and start.
        let long = call(restarted, String(repeating: "x", count: 9000), result: refused, ran: false)
        XCTAssertLessThan(string(long.requests.first?.1["call"]).count, 1500); XCTAssertTrue(string(long.requests.first?.1["call"]).contains("\"long\":"))
        XCTAssertEqual(restarted.failures, [])
    }
    #endif
}
