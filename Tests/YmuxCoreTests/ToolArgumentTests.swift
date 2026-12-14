import XCTest
import YmuxProtocol
@testable import YmuxCore

/// #423: the goal manager created a local goal with `description`, which ymux_update_goal didn't
/// take; the call answered "Saved", and the goal and its lead had only the title. Creating now
/// takes description, and every ymux tool refuses arguments it doesn't have. The host API
/// (remote hosts, the iPhone) keeps ignoring fields it doesn't know.
@MainActor final class ToolArgumentTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let root: URL; let manager: Session; let alpha: Project }
    private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-tool-args-" + UUID().uuidString)
        roots.append(root)
        for project in ["Alpha", "0_meta"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + project), withIntermediateDirectories: true)
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path
        c.state.settings.executable = root.appendingPathComponent("offline").path
        c.discoverProjects()
        c.state.settings.metaProject = try XCTUnwrap(c.projects.first { $0.name == "0_meta" }).id
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: "fixture-model", name: "Fixture model", efforts: ["low"], defaultEffort: "low", isDefault: true)]
        var manager = Session(projectID: c.state.settings.metaProject, title: "Goal manager", workspace: c.state.settings.metaProject, manager: true)
        manager.threadID = "manager-thread"
        c.state.sessions = [manager]
        return Setup(c: c, root: root, manager: manager, alpha: try XCTUnwrap(c.projects.first { $0.name == "Alpha" }))
    }

    private func call(_ c: Coordinator, _ s: Session, _ name: String, _ args: Object) async -> (ok: Bool, text: String) {
        let response = await c.executeTool(id: 1, params: ["threadId": s.threadID, "callId": UUID().uuidString, "tool": name, "arguments": args])
        return (response["success"] as? Bool == true, string(((response["contentItems"] as? [Object]) ?? []).first?["text"]))
    }

    private func waitFor(_ label: String, timeout: TimeInterval = 10, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), "Timed out waiting for " + label)
    }

    private static let description = """
    # Strict arguments

    The goal manager's whole request, as the user wrote it. MARKER-423-DESCRIPTION

    1. Take description when creating a local goal.
    2. Refuse unknown arguments.
    """ + String(repeating: "\nMore context for the lead.", count: 100)

    // MARK: description when creating

    func testGoalManagerCreatesALocalGoalWithItsDescription() async throws {
        let s = try fixture(); defer { s.c.client.disconnect() }
        let log = s.root.appendingPathComponent("provider.jsonl")
        let peer = try WebSocketFixture(threadLifecycle: true, payloadLog: log)
        defer { withExtendedLifetime(peer) {} }
        try await s.c.client.connect(endpoint: peer.endpoint, token: "fixture")

        let made = await call(s.c, s.manager, "ymux_update_goal", ["title": "Strict arguments", "project_ids": [s.alpha.id], "work_state": "agent", "description": Self.description])
        XCTAssertTrue(made.ok, made.text)
        let id = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(made.text.utf8)) as? Object)?["id"] as? String)
        let goal = try XCTUnwrap(s.c.state.goals?.first { $0.id == id })
        XCTAssertEqual(goal.detail, Self.description)
        let first = try XCTUnwrap(s.c.goalLedger(id).first)
        XCTAssertEqual(first.kind, "description"); XCTAssertEqual(first.body, Self.description, "The discussion starts with the whole description, as New goal's does")

        // The lead's first turn, as for a goal from New goal: the prompt has it read the goal, and
        // ymux_read_goal gives it the description (the prompt itself doesn't repeat it).
        try await waitFor("the new lead's first turn") { s.c.state.receipts.contains { $0.operation == "turn/start" && $0.state == "Accepted" } }
        let lead = try XCTUnwrap(s.c.goalOwner(try XCTUnwrap(s.c.state.goals?.first { $0.id == id })))
        XCTAssertNotEqual(lead.id, s.manager.id)
        let sent = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains("\"turn/start\"") }
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.contains("ymux goal reconciliation for IDs: \(id). Read these goals") == true, String(sent.first ?? ""))
        let read = await call(s.c, lead, "ymux_read_goal", ["goal_id": id])
        XCTAssertTrue(read.ok, read.text)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(read.text.utf8)) as? Object)?["detail"] as? String, Self.description)
        let ledger = await call(s.c, lead, "ymux_read_goal_ledger", ["goal_id": id])
        XCTAssertTrue(ledger.text.contains("MARKER-423-DESCRIPTION"), ledger.text)
    }

    func testDescriptionMatchesTheNewGoalSheet() throws {
        // The New goal sheet's path (createGoal) and the goal manager's give the same first entry.
        let s = try fixture()
        let sheet = try s.c.createGoal(title: "From the sheet", detail: Self.description, projectIDs: [s.alpha.id], workState: .human, humanAction: "Wait")
        let tool = try s.c.updateGoal(managerID: s.manager.id, args: ["title": "From the tool", "description": Self.description, "project_ids": [s.alpha.id], "work_state": "human", "human_actions": ["Wait"]], automaticOwner: true)
        XCTAssertEqual(s.c.goalLedger(sheet.id).first?.body, s.c.goalLedger(tool.id).first?.body)
        XCTAssertEqual(s.c.goalLedger(tool.id).first?.kind, "description")
    }

    func testDescriptionOnAnExistingGoalIsRefused() async throws {
        let s = try fixture()
        let goal = try s.c.updateGoal(managerID: s.manager.id, args: ["title": "Existing", "description": "Original text.", "project_ids": [s.alpha.id], "work_state": "human", "human_actions": ["Wait"]])
        let refused = await call(s.c, s.manager, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": goal.revision, "description": "Replacement"])
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.text.contains("description applies only when you create a goal"), refused.text)
        XCTAssertEqual(s.c.state.goals?.first { $0.id == goal.id }?.detail, "Original text.")
        XCTAssertEqual(s.c.state.goals?.first { $0.id == goal.id }?.revision, goal.revision, "Nothing was saved")
    }

    func testDescriptionAndDetailTogetherAreRefused() async throws {
        let s = try fixture()
        let refused = await call(s.c, s.manager, "ymux_update_goal", ["title": "Both", "description": "One", "detail": "Two", "project_ids": [s.alpha.id]])
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.text.contains("once, as description"), refused.text)
        XCTAssertEqual(s.c.state.goals ?? [], [])
    }

    func testDetailStillCreatesAsBefore() throws {
        let s = try fixture()
        let goal = try s.c.updateGoal(managerID: s.manager.id, args: ["title": "Old name", "detail": "Older callers send detail.", "project_ids": [s.alpha.id], "work_state": "human", "human_actions": ["Wait"]])
        XCTAssertEqual(s.c.goalLedger(goal.id).first?.body, "Older callers send detail.")
    }

    // MARK: description edits (#467)

    func testUpdateSignatureNamesTheReplacementEvenWithoutParameterDocs() throws {
        for tools in [Coordinator.leadTools, Coordinator.tools] {
            let update = try XCTUnwrap(tools.first { string($0["name"]) == "ymux_update_goal" })
            let fields = object(object(update["inputSchema"])["properties"])
            for name in ["description", "replace_description", "ledger_message"] {
                XCTAssertEqual(object(fields[name])["type"] as? String, "string", name)
            }
            XCTAssertNil(fields["detail"])
        }
        XCTAssertNotNil(Coordinator.unknownArgumentsError(tool: "ymux_read_goal", args: ["detail": "unexpected"]))
    }

    func testProgressKeepsTheRequestAndBothEditNamesReplaceIt() async throws {
        let s = try fixture()
        let goal = try s.c.updateGoal(managerID: s.manager.id, args: ["title": "Report", "description": Self.description])
        let request = try XCTUnwrap(s.c.goalLedger(goal.id).first)
        func update(_ fields: Object) async throws -> Goal {
            var args = fields
            args["goal_id"] = goal.id
            args["expected_revision"] = s.c.state.goals?.first?.revision
            let result = await call(s.c, s.manager, "ymux_update_goal", args)
            XCTAssertTrue(result.ok, result.text)
            return try XCTUnwrap(s.c.state.goals?.first)
        }
        for progress in ["Collected data.", "Checked totals.", "Report ready."] {
            let saved = try await update(["ledger_message": progress])
            XCTAssertEqual(saved.detail, Self.description)
            XCTAssertEqual(s.c.goalLedger(goal.id).first, request)
            XCTAssertEqual(s.c.goalLedger(goal.id).last?.body, progress)
        }
        for key in ["replace_description", "detail"] {
            let replacement = "Revised via " + key
            let saved = try await update([key: replacement])
            XCTAssertEqual(saved.detail, replacement)
            XCTAssertEqual(s.c.goalLedger(goal.id).first?.body, replacement)
        }
    }

    func testReplacementNeedsAnExistingGoalAndOneText() async throws {
        let s = try fixture()
        let create = await call(s.c, s.manager, "ymux_update_goal", ["title": "New", "replace_description": "Text"])
        XCTAssertFalse(create.ok)
        XCTAssertTrue(s.c.state.goals?.isEmpty ?? true)
        let goal = try s.c.updateGoal(managerID: s.manager.id, args: ["title": "Existing", "description": "Original"])
        for fields: Object in [["replace_description": "New", "detail": "Old"], ["replace_description": 42]] {
            var args = fields
            args["goal_id"] = goal.id
            args["expected_revision"] = goal.revision
            let result = await call(s.c, s.manager, "ymux_update_goal", args)
            XCTAssertFalse(result.ok)
            XCTAssertEqual(s.c.state.goals?.first, goal)
        }
    }

    // MARK: unknown arguments

    /// Before #423 this call answered "Saved" and dropped `descriptoin`.
    func testUnknownArgumentIsRefusedWithTheToolsArguments() async throws {
        let s = try fixture()
        let refused = await call(s.c, s.manager, "ymux_update_goal", ["title": "Typo", "descriptoin": "Lost text", "project_ids": [s.alpha.id], "work_state": "agent"])
        XCTAssertFalse(refused.ok, refused.text)
        XCTAssertTrue(refused.text.hasPrefix("ymux_update_goal has no argument named descriptoin, so nothing was done."), refused.text)
        for name in ["title", "description", "replace_description", "project_ids", "goal_id", "expected_revision", "ledger_message"] {
            XCTAssertTrue(refused.text.contains(name), "The error lists \(name): \(refused.text)")
        }
        XCTAssertEqual(s.c.state.goals ?? [], [], "Nothing was created")
        XCTAssertTrue(s.c.state.toolResults.isEmpty, "A refused call leaves no result to replay")
    }

    func testEveryYmuxToolRefusesAnUnknownArgument() async throws {
        let s = try fixture()
        let names = Coordinator.toolArgumentNames
        XCTAssertGreaterThan(names.count, 40)
        for (name, known) in names.sorted(by: { $0.key < $1.key }) {
            XCTAssertTrue(name.hasPrefix("ymux_"), name)
            let refused = await call(s.c, s.manager, name, ["not_an_argument_423": true])
            XCTAssertFalse(refused.ok, name)
            XCTAssertTrue(refused.text.hasPrefix("\(name) has no argument named not_an_argument_423, so nothing was done."), refused.text)
            if known.isEmpty { XCTAssertTrue(refused.text.contains("It takes no arguments."), refused.text) }
            else { XCTAssertTrue(refused.text.contains("It takes: " + known.sorted().joined(separator: ", ") + "."), refused.text) }
        }
        let two = await call(s.c, s.manager, "ymux_list_models", ["b": 1, "a": 2])
        XCTAssertTrue(two.text.hasPrefix("ymux_list_models has no arguments named a, b,"), two.text)
    }

    func testEveryArgumentInEveryOfferedSchemaPassesTheCheck() {
        // Each role's tool list, as sessions are offered it: every property it lists is accepted.
        let lists = [Coordinator.tools, Coordinator.leadTools, Coordinator.communicationTools, Coordinator.quickChatTools, Coordinator.sideChatTools,
                     Coordinator.handoffTools, Coordinator.localTaskTools, [Coordinator.legacyWaitTool]]
        for tool in lists.flatMap({ $0 }) {
            let name = string(tool["name"])
            let schema = try? XCTUnwrap(tool["inputSchema"] as? Object)
            XCTAssertEqual(schema?["additionalProperties"] as? Bool, false, name)
            let all = (schema?["properties"] as? Object ?? [:]).mapValues { _ in true as Any }
            XCTAssertNil(Coordinator.unknownArgumentsError(tool: name, args: all), name)
            XCTAssertNil(Coordinator.unknownArgumentsError(tool: name, args: [:]), name)
        }
        XCTAssertNil(Coordinator.unknownArgumentsError(tool: "not_a_ymux_tool", args: ["x": 1]), "Unknown tools are refused by name later")
    }

    func testValidCallsWithEveryOptionalArgumentStillWork() async throws {
        let s = try fixture()
        let goal = try s.c.updateGoal(managerID: s.manager.id, args: ["title": "Read me", "description": "Text", "project_ids": [s.alpha.id], "work_state": "human", "human_actions": ["Wait"]])
        let calls: [(String, Object)] = [
            ("ymux_list_models", [:]),
            ("ymux_list_goals", ["status": "all", "query": "Read", "after_id": "", "limit": 5]),
            ("ymux_read_goal", ["goal_id": goal.id, "after_worker_id": "", "after_child_id": "", "evidence_before_id": "", "evidence_session_id": "", "evidence_id": "",
                                "full_artifact_descriptions": true, "include_finished_artifacts": true, "limit": 5]),
            ("ymux_read_goal_ledger", ["goal_id": goal.id, "after_id": "", "before_id": "", "limit": 5]),
            ("ymux_list_sessions", ["include_archived": true, "goal_id": goal.id, "project_id": s.alpha.id]),
            ("ymux_read_inbox", ["acknowledge_ids": [String](), "source_ids": [String]()]),
            ("ymux_list_projects", ["include_archived": true]),
            ("ymux_guide", ["topic": "inline_apps"]),
            ("ymux_update_goal", ["goal_id": goal.id, "expected_revision": goal.revision, "title": "Read me again", "detail": "New text", "ledger_message": "Changed.",
                                  "work_state": "human", "human_actions": ["Wait more"], "completion_evidence": "", "acknowledge_ids": [String](), "status": "active"]),
        ]
        for (name, args) in calls {
            let result = await call(s.c, s.manager, name, args)
            XCTAssertTrue(result.ok, "\(name): \(result.text)")
        }
    }

    func testClaudeCodesOwnEventKeysAreNotArguments() async throws {
        // A plugin from before #395 sends the whole tool.call event; those keys are dropped first.
        let args = TerminalCLISessionsKeys.arguments(["tool": "mcp__ymux__ymux_list_models", "tool_use_id": "t1", "agentId": "a", "requestMeta": [:]])
        XCTAssertTrue(args.isEmpty)
        XCTAssertNil(Coordinator.unknownArgumentsError(tool: "ymux_list_models", args: args))
    }

    // MARK: the host API stays lenient

    func testRemoteHostsAndThePhoneMaySendFieldsTheHostDoesntKnow() async throws {
        let s = try fixture()
        let service = HostService(model: s.c, hostName: "test-host", ymuxVersion: "9.9.9")
        defer { withExtendedLifetime(service) {} }
        for (via, identity) in [("tailscale", "phone"), ("ymuxd", "user")] {
            let raw = MemoryPipe(); pipes.append(raw)
            service.serve(raw.host, caller: .human(via: via, identity: identity))
            func send(_ id: String, _ line: String) async throws -> [String: Any] {
                raw.client.send(line)
                while let reply = await raw.client.receive() {
                    let message = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
                    if message["id"] as? String == id { return message }
                }
                XCTFail("closed"); return [:]
            }
            let hello = try await send("1", #"{"id":"1","method":"hello","futureEnvelope":true,"params":{"protocols":[2,1],"client":"future","futureHello":[1,2]}}"#)
            XCTAssertNotNil(hello["result"], "\(identity): \(hello)")
            let request = UUID().uuidString
            let created = try await send("2", #"{"id":"2","method":"goal.create","params":{"title":"From \#(identity)","detail":"Body","projectIDs":["\#(s.alpha.id)"],"requestID":"\#(request)","futureField":{"x":1},"description":"ignored"}}"#)
            XCTAssertNil(created["error"], "\(identity): \(created)")
            let goal = try XCTUnwrap(s.c.state.goals?.first { $0.title == "From \(identity)" }, "\(identity): \(created)")
            XCTAssertEqual(goal.detail, "Body")
        }
    }
}

/// The filter `TerminalCLISessions` applies to a Claude Code or Pi tool call's arguments.
private enum TerminalCLISessionsKeys {
    static func arguments(_ event: Object) -> Object { Coordinator.toolArguments(event) }
}
