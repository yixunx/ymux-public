import XCTest
import YmuxProtocol
@testable import YmuxCore

/// The card ymux makes of each kind of request, and what its choices send back.
final class AgentRequestCardTests: XCTestCase {
    private func request(_ method: String, _ params: Object) -> Attention { Attention(id: "r", wireID: 1, method: method, params: params, sessionID: "s", generation: 0) }
    private func card(_ method: String, _ params: Object) throws -> AgentRequestCard { try XCTUnwrap(request(method, params).card) }
    private func labels(_ card: AgentRequestCard) -> [String] { card.options.map(\.label) }

    func testCodexCommandOffersWhatCodexAllows() throws {
        let rule: Object = ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["git", "push"]]]
        let shown = try card("item/commandExecution/requestApproval", ["command": "/bin/zsh -lc 'git push origin main'", "cwd": "/work", "reason": "Needs the network", "availableDecisions": ["accept", rule, "cancel"]])
        XCTAssertEqual(shown.command, "git push origin main"); XCTAssertEqual(shown.folder, "/work"); XCTAssertEqual(shown.reason, "Needs the network")
        XCTAssertEqual(labels(shown), ["Allow once", "Always allow", "Deny"])
        XCTAssertEqual(shown.options[1].note, "Saves a Codex rule: commands that start with `git push` run without asking, in every session.")
        XCTAssertEqual(shown.options.map { jsonText($0.response) }, [["decision": "accept"], ["decision": rule], ["decision": "decline"]].map { jsonText($0) })
        // An older app-server names no decisions: Codex's own defaults.
        XCTAssertEqual(labels(try card("item/commandExecution/requestApproval", ["command": "ls"])), ["Allow once", "Deny"])
        XCTAssertEqual(labels(try card("item/commandExecution/requestApproval", ["command": "ls", "proposedExecpolicyAmendment": ["ls"]])), ["Allow once", "Always allow", "Deny"])
        XCTAssertEqual(labels(try card("item/commandExecution/requestApproval", ["command": "ls", "proposedExecpolicyAmendment": ["ls"], "additionalPermissions": ["network": ["enabled": true]]])), ["Allow once", "Deny"])
        // A rule nobody can read isn't offered.
        XCTAssertEqual(labels(try card("item/commandExecution/requestApproval", ["availableDecisions": ["accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["sh", "a\nb"]]]]])), ["Allow once", "Deny"])
        // Nothing known about it still takes a yes or no.
        XCTAssertEqual(labels(try card("item/commandExecution/requestApproval", [:])), ["Allow once", "Deny"])
    }
    func testCodexNetworkRequestNamesTheHost() throws {
        let shown = try card("item/commandExecution/requestApproval", ["command": "curl https://example.com", "networkApprovalContext": ["host": "example.com", "protocol": "https"],
                                                                      "proposedNetworkPolicyAmendments": [["host": "example.com", "action": "allow"], ["host": "example.com", "action": "deny"]]])
        XCTAssertEqual(shown.title, "Connect to example.com"); XCTAssertEqual(shown.kind, "network")
        XCTAssertEqual(labels(shown), ["Allow once", "Allow for session", "Always allow", "Deny"])
        XCTAssertEqual(jsonText(shown.options[2].response), jsonText(["decision": ["applyNetworkPolicyAmendment": ["network_policy_amendment": ["host": "example.com", "action": "allow"]]]]))
    }
    /// The user approves what's shown, so the shell around a command only goes when its words are read exactly.
    func testCommandIsShownAsTheShellRunsIt() {
        let cases: [(String, String)] = [
            ("/bin/zsh -lc 'git status'", "git status"),
            ("bash -lc \"echo \\\"hi\\\" \\$HOME \\n\"", "echo \"hi\" $HOME \\n"),
            ("/bin/bash -c 'echo '" + "\\''quoted'\\'' !'", "echo 'quoted' !"),
            ("zsh -lc ls", "ls"),
            ("zsh -lc 'ls' extra", "zsh -lc 'ls' extra"),
            ("zsh -lc 'unclosed", "zsh -lc 'unclosed"),
            ("python3 -c 'print(1)'", "python3 -c 'print(1)'"),
            ("git commit -m 'a  b'", "git commit -m 'a  b'"),
        ]
        for (raw, shown) in cases { XCTAssertEqual(AgentRequestCard.withoutShell(raw), shown, raw) }
        XCTAssertEqual(AgentRequestCard.commandLine(["git", "commit", "-m", "it's"]), "git commit -m 'it'\\''s'")
        XCTAssertEqual(AgentRequestCard.commandLine(["/bin/zsh", "-lc", "npm test"]), "npm test")
    }
    func testCodexFileChangeShowsItsDiff() throws {
        let item: Object = ["type": "fileChange", "id": "i", "changes": [
            ["path": "/work/a.txt", "kind": ["type": "update", "move_path": "/work/b.txt"], "diff": "@@ -1 +1 @@\n-old\n+new"],
            ["path": "/work/new.txt", "kind": ["type": "add"], "diff": "one\ntwo\n"],
        ]]
        let shown = try card("item/fileChange/requestApproval", ["itemId": "i", AgentRequestCard.codexChanges: AgentRequestCard.codexItemChanges(item)])
        XCTAssertEqual(shown.title, "Edit 2 files")
        XCTAssertEqual(shown.changes.map(\.path), ["/work/a.txt", "/work/new.txt"]); XCTAssertEqual(shown.changes[0].movedTo, "/work/b.txt")
        XCTAssertEqual(shown.changes[1].diff, "+one\n+two")
        XCTAssertEqual(shown.options.map { string($0.response["decision"]) }, ["accept", "acceptForSession", "decline"])
        // Approving covers every file, so every file is listed; only the diffs are cut.
        let many: Object = ["type": "fileChange", "id": "i", "changes": (1...120).map { ["path": "/work/\($0).txt", "kind": ["type": "add"], "diff": String(repeating: "x", count: 1000)] as Object }]
        let all = try card("item/fileChange/requestApproval", [AgentRequestCard.codexChanges: AgentRequestCard.codexItemChanges(many)])
        XCTAssertEqual(all.title, "Edit 120 files"); XCTAssertEqual(all.changes.last?.path, "/work/120.txt"); XCTAssertEqual(all.changes.last?.diff, "… (cut short)")
        XCTAssertLessThan(all.changes.reduce(0) { $0 + $1.diff.count }, AgentRequestCard.diffLimit + 3000)
        // Its item wasn't seen, for example after ymux restarted.
        XCTAssertEqual(try card("item/fileChange/requestApproval", [:]).detail, "The changes are in the agent's terminal.")
        let long: Object = ["changes": [["path": "big", "kind": ["type": "add"], "diff": String(repeating: "x", count: 100_000)]]]
        XCTAssertLessThan(string(AgentRequestCard.codexItemChanges(long)[0]["diff"]).count, AgentRequestCard.diffLimit + 20)
    }
    func testCodexPermissionsGrantOnlyWhatWasAsked() throws {
        let shown = try card("item/permissions/requestApproval", ["reason": "Deploy", "permissions": ["network": ["enabled": true], "fileSystem": ["read": NSNull(), "write": ["/srv"]], "other": NSNull()]])
        XCTAssertEqual(shown.detail, "Network access\nWrite to /srv")
        XCTAssertEqual(jsonText(shown.options[0].response), jsonText(["permissions": ["network": ["enabled": true], "fileSystem": ["read": NSNull(), "write": ["/srv"]]], "scope": "turn"]))
        XCTAssertEqual(string(shown.options[1].response["scope"]), "session")
        XCTAssertEqual(jsonText(shown.options[2].response), jsonText(["permissions": Object(), "scope": "turn"]))
    }
    func testQuestionsAnswerByID() throws {
        let shown = try card("item/tool/requestUserInput", ["questions": [
            ["id": "a", "header": "Color", "question": "Which color?", "options": [["label": "Red", "description": "Warm"], ["label": "Blue"]]],
            ["id": "b", "question": "Token?", "isSecret": true, "options": NSNull()],
        ]])
        XCTAssertEqual(shown.title, "2 questions"); XCTAssertEqual(shown.questions[0].choices.map(\.label), ["Red", "Blue"]); XCTAssertTrue(shown.questions[1].secret)
        XCTAssertTrue(shown.options.isEmpty)
        XCTAssertNil(shown.response(answers: ["a": ["Red"]]), "Every question needs an answer")
        XCTAssertNil(shown.response(answers: ["a": ["Red"], "b": ["  "]]))
        XCTAssertEqual(shown.response(answers: ["a": ["Red"], "b": [" x "]]).map { jsonText($0) }, jsonText(["answers": ["a": ["answers": ["Red"]], "b": ["answers": ["x"]]]]))
        XCTAssertNil(request("item/tool/requestUserInput", [:]).card, "Nothing to show")
    }
    func testMCPToolApprovalAnswersTheElicitation() throws {
        let meta: Object = ["codex_approval_kind": "mcp_tool_call", "persist": ["session", "always"], "tool_title": "Create issue", "tool_params": ["title": "Bug", "count": 2]]
        let params: Object = ["mode": "form", "serverName": "github", "message": "Allow it?", "requestedSchema": ["type": "object", "properties": Object()], "_meta": meta]
        let shown = try card("mcpServer/elicitation/request", params)
        XCTAssertEqual(shown.target, "github / Create issue"); XCTAssertEqual(shown.detail, "count: 2\ntitle: Bug")
        XCTAssertEqual(labels(shown), ["Allow once", "Allow for session", "Always allow", "Deny"])
        XCTAssertEqual(jsonText(shown.options[1].response), jsonText(["action": "accept", "content": NSNull(), "_meta": ["persist": "session"]]))
        XCTAssertEqual(jsonText(shown.options[3].response), jsonText(["action": "decline", "content": NSNull(), "_meta": NSNull()]))
        // A form or a web page needs the terminal.
        XCTAssertNil(request("mcpServer/elicitation/request", params.merging(["requestedSchema": ["properties": ["name": ["type": "string"]]]]) { $1 }).card)
        XCTAssertNil(request("mcpServer/elicitation/request", ["mode": "url", "url": "https://example.com"]).card)
    }
    /// The iPhone names an option by its ID; the Mac and older clients send Codex's own answer.
    func testAnswerNamesAnOptionOrIsTheAgentsOwn() {
        let codex = request("item/commandExecution/requestApproval", ["command": "ls", "proposedExecpolicyAmendment": ["ls"]])
        XCTAssertEqual(jsonText(codex.agentResponse(["decision": "allow_once"])), jsonText(["decision": "accept"]))
        XCTAssertEqual(jsonText(codex.agentResponse(["decision": "allow_similar"])), jsonText(["decision": ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["ls"]]]]))
        XCTAssertEqual(jsonText(codex.agentResponse(["decision": "deny"])), jsonText(["decision": "decline"]))
        XCTAssertEqual(jsonText(codex.agentResponse(["decision": "decline"])), jsonText(["decision": "decline"]))
        XCTAssertEqual(jsonText(codex.agentResponse(["decision": "cancel"])), jsonText(["decision": "cancel"]))
        let agy = request(Attention.agyApproval, ["toolTitle": "Run command", "command": "ls"])
        XCTAssertEqual(jsonText(agy.agentResponse(["decision": "allow_session", "rule": "command(ls)"])), jsonText(["decision": "allow_session", "rule": "command(ls)"]))
        XCTAssertNil(request("pi/requestApproval", ["tool": "bash"]).card)
        XCTAssertNil(request("claude/requestApproval", ["tool": "Bash"]).card, "Only a notification: ymux doesn't know what's asked")
    }

    /// An open terminal shows the same prompt; ymux may answer all the same, and the terminal hears of it.
    @MainActor func testCodexAnswerDoesNotNeedTheTerminalClosed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        var worker = Session(projectID: "p", title: "Worker", workspace: "/work"); worker.threadID = "t"
        c.state.sessions = [worker]; c.embeddedAttachments.insert(worker.id)
        c.client.onNotification?("turn/started", ["threadId": "t", "turn": ["id": "turn"]])
        c.client.onNotification?("item/started", ["threadId": "t", "turnId": "turn", "item": ["type": "fileChange", "id": "i", "changes": [["path": "/work/a", "kind": ["type": "add"], "diff": "hi\n"]]]])
        await c.client.onRequest?(7, "item/fileChange/requestApproval", ["threadId": "t", "turnId": "turn", "itemId": "i"])
        let asked = try XCTUnwrap(c.attention.first)
        XCTAssertEqual(asked.card?.title, "Create a"); XCTAssertEqual(asked.card?.changes.first?.diff, "+hi")
        do { try await c.answer(asked, response: ["decision": "accept"]); XCTFail("There's no app-server here") }
        catch { XCTAssertEqual(error.localizedDescription, "Disconnected") }
        XCTAssertEqual(c.attention.count, 1, "Codex confirms before it goes")
        c.client.onNotification?("item/completed", ["threadId": "t", "turnId": "turn", "item": ["type": "fileChange", "id": "i"]])
        XCTAssertTrue(c.codexFileChanges.isEmpty)
        c.client.onNotification?("serverRequest/resolved", ["threadId": "t", "requestId": 7])
        XCTAssertTrue(c.attention.isEmpty)
        // A restarted app-server uses the number again. The old request's answer, sent late from another Mac, isn't for this one.
        await c.client.onRequest?(7, "item/commandExecution/requestApproval", ["threadId": "t", "turnId": "turn", "command": "rm -rf x"])
        let next = try XCTUnwrap(c.attention.first)
        XCTAssertNotEqual(next.id, asked.id)
        let late = try await HostService(model: c, hostName: "h", ymuxVersion: "t").workspaceFeed.answer(HostAPI.AttentionAnswer(attentionID: asked.id, response: .object(["decision": .string("accept")]), requestID: UUID().uuidString))
        XCTAssertEqual(late.outcome, "gone")
        await c.client.onRequest?(7, "item/commandExecution/requestApproval", ["threadId": "t", "turnId": "turn", "command": "rm -rf x"])
        XCTAssertEqual(c.attention.map(\.id), [next.id], "Sent again, it's the same request")
    }

    @MainActor func testRequestPlaceIsWhereThePageListsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        let manager = Session(projectID: "p", title: "Manager", workspace: "/w", manager: true)
        var lead = Session(projectID: "p", title: "Lead", workspace: "/w", manager: true), side = Session(projectID: "p", title: "Side", workspace: "/w"), loose = Session(projectID: "p", title: "Loose", workspace: "/w")
        var goal = Goal(managerID: lead.id, title: "Goal"); lead.coordinatorGoalID = goal.id
        side.standalone = true; side.sideChatGoalID = goal.id; loose.parentID = manager.id
        var worker = Session(projectID: "p", title: "Worker", workspace: "/w"); worker.goalID = goal.id
        c.state.sessions = [manager, lead, side, loose, worker]; c.state.goals = [goal]
        XCTAssertEqual([manager, lead, worker, side, loose].map { c.view.requestPlace($0) }, [.discussion, .needsYou, .needsYou, .panel, .panel])
        goal.status = "done"; c.state.goals = [goal]
        XCTAssertEqual(c.view.requestPlace(worker), .panel, "A done goal has no Needs you")
    }

    /// An older phone draws "Allow once" and "Deny" on everything in `pendingApprovals`, with one part of the request, so what that doesn't fit comes apart from it.
    @MainActor func testSideChatAndSubgoalCardsBelongToTheirOwnGoals() throws {
        let f = try HibernationFixture(), c = f.c; defer { f.tearDown() }
        var child = Goal(managerID: f.lead, title: "Child")
        child.parentGoalID = f.goal
        var side = Session(projectID: "p", title: "Aside", workspace: "/tmp")
        side.standalone = true; side.sideChatGoalID = f.goal
        var worker = Session(projectID: "p", title: "Child worker", workspace: "/tmp")
        worker.goalID = child.id
        c.state.goals?.append(child)
        c.state.sessions += [side, worker]
        c.attention = [side, worker].map {
            Attention(id: $0.id, wireID: 1, method: Attention.agyApproval,
                      params: ["toolKind": "mcp", "mcpServer": "docs", "mcpTool": "read"], sessionID: $0.id, generation: 0)
        }
        let summaries = HostService(model: c, hostName: "h", ymuxVersion: "t").goalsList().goals
        let parent = try XCTUnwrap(summaries.first { $0.id == f.goal })
        XCTAssertEqual(parent.pendingApprovals?.map(\.id), [side.id])
        XCTAssertEqual(parent.pendingApprovals?.first?.target, "docs / read")
        XCTAssertEqual(parent.pendingApprovals?.first?.detail, "docs / read")
        XCTAssertEqual(summaries.first { $0.id == child.id }?.pendingApprovals?.map(\.id), [worker.id])
    }

    @MainActor func testPhoneGetsApprovalsAndQuestionsApart() throws {
        let f = try HibernationFixture(), c = f.c; defer { f.tearDown() }
        let folder = c.state.sessions[f.index(f.worker)].workspace
        c.attention = [
            Attention(id: "a", wireID: 1, method: "item/commandExecution/requestApproval", params: ["command": "/bin/zsh -lc 'make install'", "cwd": folder, "proposedExecpolicyAmendment": ["make"]], sessionID: f.worker, generation: 0),
            Attention(id: "q", wireID: 2, method: "item/tool/requestUserInput", params: ["questions": [["id": "x", "question": "Which?", "options": [["label": "One", "description": "First"]]]]], sessionID: f.worker, generation: 0),
            Attention(id: "t", wireID: 3, method: "claude/requestApproval", params: ClaudeDialogCard.params(["tool": "Bash", "input": ["command": "rm x"], "reason": "Outside the folder", "answerable": false], workspace: folder), sessionID: f.worker, generation: 0),
            Attention(id: "n", wireID: 4, method: "claude/requestApproval", params: ["tool": "Bash"], sessionID: f.worker, generation: 0),
            Attention(id: "p", wireID: 5, method: "item/permissions/requestApproval", params: ["permissions": ["network": ["enabled": true]]], sessionID: f.worker, generation: 0),
            Attention(id: "w", wireID: 6, method: "item/commandExecution/requestApproval", params: ["command": "ls", "additionalPermissions": ["network": ["enabled": true]]], sessionID: f.worker, generation: 0),
            Attention(id: "g", wireID: 7, method: Attention.agyApproval, params: ["toolTitle": "Run command", "command": "ls", "path": "/x"], sessionID: f.worker, generation: 0),
            Attention(id: "e", wireID: 8, method: "item/fileChange/requestApproval", params: [AgentRequestCard.codexChanges: (1...102).map { ["path": folder + "/\($0)", "kind": "add", "diff": "+x"] as Object }], sessionID: f.worker, generation: 0),
        ]
        let goal = try XCTUnwrap(HostService(model: c, hostName: "h", ymuxVersion: "t").goalsList().goals.first { $0.id == f.goal })
        XCTAssertEqual(goal.pendingApprovals?.map(\.id), ["a", "g"]); XCTAssertEqual(goal.pendingRequests?.map(\.id), ["q", "t", "p", "w", "e"])
        let approval = try XCTUnwrap(goal.pendingApprovals?.first)
        XCTAssertEqual(approval.command, "make install"); XCTAssertNil(approval.folder); XCTAssertEqual(approval.options.map(\.id), ["allow_once", "allow_similar", "deny"]); XCTAssertNotNil(approval.options[1].note)
        XCTAssertEqual(goal.pendingRequests?[0].questions?.first?.choices, [.init(label: "One", detail: "First")])
        XCTAssertEqual(goal.pendingRequests?[1].inTerminal, true); XCTAssertEqual(goal.pendingRequests?[1].options, []); XCTAssertEqual(goal.pendingRequests?[1].reason, "Outside the folder")
        XCTAssertEqual(goal.pendingRequests?[4].title, "Edit 102 files"); XCTAssertEqual(goal.pendingRequests?[4].changes?.count, 101); XCTAssertEqual(goal.pendingRequests?[4].changes?.last?.path, "and 2 more files")
    }
}
