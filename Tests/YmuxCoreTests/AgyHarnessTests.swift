import Foundation
import XCTest
import YmuxAgyHooks
import YmuxProtocol
@testable import YmuxCore

final class AgyHarnessTests: XCTestCase {
    let low = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
    let thread = "12345678-1111-2222-3333-000000000001"

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func cli(_ root: URL, version: String = "1.6.4") throws -> URL {
        let path = root.appendingPathComponent("fake-agy")
        let script = """
        #!/bin/sh
        case "$1" in
          --version) echo \(version) ;;
          models) printf 'loading...\\ngemini-helium-low\\tHelium (Low)\\ngemini-helium-xhigh\\tHelium (XHigh)\\ngemini-helium-low\\tHelium (Low)\\ngemini-pro-orchestrator\\tOrchestrator\\n' ;;
          *) touch "$HOME/unexpected" ;;
        esac
        """
        try script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path
    }

    func testDiscoveryAndAllowlist() throws {
        let root = try temporary()
        let rows = try AgyCatalog.load(executable: cli(root).path, environment: ["HOME": root.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected").path))
        XCTAssertEqual(rows.map(\.model), ["gemini-helium", "gemini-pro-orchestrator"])
        XCTAssertEqual(rows[0].efforts, ["low", "xhigh"]); XCTAssertEqual(rows[1].efforts, [""])
        XCTAssertEqual(rows[0].choices.first, low)
        for level in AgyCatalog.efforts {
            let choice = try XCTUnwrap(AgyCatalog.choice("claude-opus-5-5-" + level))
            XCTAssertEqual(choice.effort, level); XCTAssertEqual(choice.model, "claude-opus-5-5")
        }
        var settings = Settings()
        let old = ModelCapability.codex([["model": "c"]]) + ModelCapability.claude([["value": "a"]])
        settings.modelCatalog = old + rows
        XCTAssertEqual(StateCaches().availableModelChoices(settings: settings), old.flatMap(\.choices))
        settings.allowedModels = [old[0].choices[0]]
        XCTAssertEqual(StateCaches().availableModelChoices(settings: settings), settings.allowedModels)
        settings.allowedModels?.append(low)
        XCTAssertEqual(StateCaches().availableModelChoices(settings: settings), settings.allowedModels)
        settings.defaultModel = low
        XCTAssertEqual(settings.modelsForRemoteHosts.defaultModel, low)
        XCTAssertEqual(settings.modelsForRemoteHosts.enabledAgy, [low])
        XCTAssertEqual(settings.modelsForRemoteHosts.disabled.filter { $0.provider == .agy }, rows.flatMap(\.choices).filter { $0 != low })
        XCTAssertThrowsError(try AgyCatalog.load(executable: cli(root, version: "1.6.3").path, environment: ["HOME": root.path])) {
            XCTAssertTrue($0.localizedDescription.contains("1.6.4"))
        }
        XCTAssertThrowsError(try AgyCatalog.parse("not logged in")) { XCTAssertTrue($0.localizedDescription.contains("agy login")) }
    }

    func testMergePreservesUserSettingsAndBackupsAndRefusesInvalidFiles() throws {
        let root = try temporary(), hooks = root.appendingPathComponent("hooks.json"), mcp = root.appendingPathComponent("mcp_config.json")
        let original = Data(#"{"user":{"Stop":[{"command":"custom"}]}}"#.utf8)
        let existing = Data(#"{"other":123,"mcpServers":{"user":{"command":"keep"}}}"#.utf8)
        try original.write(to: hooks); try existing.write(to: mcp)
        let names = ["ymux_send_message", "ymux_read_inbox"]
        try AgyConfiguration.install(in: root, names: names)
        let a = try Data(contentsOf: hooks), b = try Data(contentsOf: mcp)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: a) as? Object)
        XCTAssertNotNil(obj["user"])
        XCTAssertEqual(Set(object(obj["ymux"]).keys), ["PreInvocation", "SessionStart", "PreToolUse", "PostToolUse", "Stop"])
        let servers = try XCTUnwrap(try JSONSerialization.jsonObject(with: b) as? Object)
        XCTAssertEqual(servers["other"] as? Int, 123)
        let entries = object(servers["mcpServers"]), ymux = object(entries["ymux"])
        XCTAssertEqual(object(entries["user"])["command"] as? String, "keep")
        XCTAssertGreaterThan(ymux["timeoutSeconds"] as? Int ?? 0, 1800)
        XCTAssertEqual(Set(object(ymux["tools"]).keys), Set(names))
        XCTAssertTrue(object(object(ymux["tools"])[names[0]])["eager"] as? Bool == true)
        for bytes in [a, b] {
            let text = String(decoding: bytes, as: UTF8.self)
            XCTAssertTrue(text.contains("YMUX_AGY_HELPER")); XCTAssertFalse(text.contains(".app/"))
        }
        let files = FileManager.default, stamp = Date(timeIntervalSince1970: 1_000_000)
        for file in [hooks, mcp] { try files.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path) }
        try AgyConfiguration.install(in: root, names: names.reversed())
        XCTAssertEqual(try Data(contentsOf: hooks), a); XCTAssertEqual(try Data(contentsOf: mcp), b)
        for file in [hooks, mcp] {
            XCTAssertEqual(try files.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, stamp)
        }
        XCTAssertEqual(try Data(contentsOf: hooks.appendingPathExtension("ymux-backup")), original)
        XCTAssertEqual(try Data(contentsOf: mcp.appendingPathExtension("ymux-backup")), existing)
        for invalid in ["{", "[]", #"{"mcpServers":[]}"#, #"{"mcpServers":{"ymux":{"command":"user"}}}"#] {
            try original.write(to: hooks); try Data(invalid.utf8).write(to: mcp)
            XCTAssertThrowsError(try AgyConfiguration.install(in: root, names: names))
            XCTAssertEqual(try Data(contentsOf: hooks), original)
            XCTAssertEqual(try String(contentsOf: mcp), invalid)
        }
    }
    func testUpgradeOwnEntriesKeepsOriginalBackupsAndEagerTools() throws {
        let root = try temporary(), hooks = root.appendingPathComponent("hooks.json"), mcp = root.appendingPathComponent("mcp_config.json")
        let userHooks = Data(#"{"user":{"Stop":[{"command":"custom"}]}}"#.utf8)
        let userMCP = Data(#"{"mcpServers":{"user":{"command":"keep"}}}"#.utf8)
        try userHooks.write(to: hooks); try userMCP.write(to: mcp)
        try AgyConfiguration.install(in: root, names: ["ymux_read_inbox"])
        let currentHooks = try Data(contentsOf: hooks)

        // Simulate another build changing its events, matcher, commands and server arguments.
        let older = #"{"Stop":[{"command":"exec $YMUX_AGY_HELPER old-hook","timeout":30}],"PreToolUse":[{"matcher":"old","hooks":[{"command":"$YMUX_AGY_HELPER hook"}]}]}"#
        var oldHooks = object(try JSONSerialization.jsonObject(with: userHooks))
        oldHooks["ymux"] = try JSONSerialization.jsonObject(with: Data(older.utf8))
        try JSONSerialization.data(withJSONObject: oldHooks).write(to: hooks)
        let oldMCP = #"{"mcpServers":{"user":{"command":"keep"},"ymux":{"command":"/bin/sh","args":["-c","exec ${YMUX_AGY_HELPER} old-mcp"],"timeoutSeconds":60,"tools":{"ymux_read_inbox":{"eager":true}}}}}"#
        try Data(oldMCP.utf8).write(to: mcp)
        try AgyConfiguration.install(in: root, names: ["ymux_send_message"])
        XCTAssertEqual(try Data(contentsOf: hooks), currentHooks)
        let entries = object(object(try JSONSerialization.jsonObject(with: Data(contentsOf: mcp)))["mcpServers"])
        let server = object(entries["ymux"]), tools = object(server["tools"])
        XCTAssertEqual(object(entries["user"])["command"] as? String, "keep")
        XCTAssertEqual(server["args"] as? [String], ["-c", AgyConfiguration.server])
        XCTAssertEqual(server["timeoutSeconds"] as? Int, 86400)
        XCTAssertEqual(Set(tools.keys), ["ymux_read_inbox", "ymux_send_message"])
        for tool in tools.values { XCTAssertEqual(object(tool)["eager"] as? Bool, true) }

        try AgyConfiguration.install(in: root, names: ["ymux_wait_for_updates"])
        XCTAssertEqual(try Data(contentsOf: hooks.appendingPathExtension("ymux-backup")), userHooks)
        XCTAssertEqual(try Data(contentsOf: mcp.appendingPathExtension("ymux-backup")), userMCP)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       ["hooks.json", "hooks.json.ymux-backup", "mcp_config.json", "mcp_config.json.ymux-backup"])
    }

    func testForeignOrMixedEntriesAreNeverOverwritten() throws {
        let root = try temporary(), hooks = root.appendingPathComponent("hooks.json"), mcp = root.appendingPathComponent("mcp_config.json")
        for (hookText, mcpText) in [
            (#"{"ymux":{}}"#, "{}"),
            (#"{"ymux":{"Stop":[{"command":"custom"}]}}"#, "{}"),
            (#"{"ymux":{"PreToolUse":[{"hooks":[{"command":"$YMUX_AGY_HELPER hook"},{"command":"custom"}]}]}}"#, "{}"),
            ("{}", #"{"mcpServers":{"ymux":{"command":"custom","args":["$YMUX_AGY_HELPER_OTHER"]}}}"#)
        ] {
            try Data(hookText.utf8).write(to: hooks); try Data(mcpText.utf8).write(to: mcp)
            XCTAssertThrowsError(try AgyConfiguration.install(in: root, names: [])) {
                XCTAssertTrue($0.localizedDescription.contains("conflicts"))
            }
            XCTAssertEqual(try Data(contentsOf: hooks), Data(hookText.utf8))
            XCTAssertEqual(try Data(contentsOf: mcp), Data(mcpText.utf8))
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["hooks.json", "mcp_config.json"])
        }
    }

    func testConfigSymlinkStopsBothEditsBeforeBackup() throws {
        let root = try temporary(), hooks = root.appendingPathComponent("hooks.json"), mcp = root.appendingPathComponent("mcp_config.json")
        let original = Data("{}".utf8)
        try original.write(to: hooks)
        try FileManager.default.createSymbolicLink(at: mcp, withDestinationURL: hooks)
        XCTAssertThrowsError(try AgyConfiguration.install(in: root, names: [])) {
            XCTAssertTrue($0.localizedDescription.contains("symbolic link"))
        }
        XCTAssertEqual(try Data(contentsOf: hooks), original)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["hooks.json", "mcp_config.json"])
    }

    private func worker() -> Session {
        var s = Session(projectID: "fixture", title: "Test", workspace: "/fixture/with 'quotes'")
        s.modelChoice = low; s.threadID = "agy-new-" + s.id; s.activity = "Idle"
        return s
    }
    @MainActor func testLaunchUsesOnlyConfirmedIDAndEphemeralSettings() async throws {
        let root = try temporary(), fake = try cli(root), c = try Coordinator(directory: root)
        c.agyHelper = fake; c.agyConfigDirectory = root.appendingPathComponent("mock-global")
        c.state.settings.agyExecutable = fake.path
        let s = worker()
        c.state.sessions = [s]
        let plan = try await c.terminalCLILaunchPlan(s.id)
        defer { c.claudeTransport?.stop() }
        XCTAssertEqual(Array(plan.arguments.prefix(5)), [fake.path, "--no-server", "--model", "gemini-helium-low", "--settings"])
        XCTAssertEqual(plan.environment["YMUX_AGY_HELPER"], fake.path)
        XCTAssertNotNil(plan.environment["YMUX_AGY_CONNECTION"])
        XCTAssertFalse(plan.shellScript.contains("YMUX_AGY_CONNECTION"))
        XCTAssertFalse(plan.shellScript.contains("trustedWorkspaces"))
        XCTAssertTrue(plan.shellScript.contains("YMUX_AGY_SETTINGS"))
        XCTAssertEqual(plan.environment["YMUX_AGY_SETTINGS"], plan.arguments.last)
        XCTAssertThrowsError(try c.embeddedTerminalCommand(s.id))
        let value = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(plan.arguments.last!.utf8)) as? Object)
        XCTAssertEqual(value["trustedWorkspaces"] as? [String], [s.workspace])
        XCTAssertEqual(value["allowNonWorkspaceAccess"] as? Bool, true)
        XCTAssertNil(value["permissions"])
        XCTAssertNil(value["enableTerminalSandbox"])
        var readOnly = s
        readOnly.readOnly = true
        XCTAssertThrowsError(try Coordinator.agyArguments(executable: fake.path, session: readOnly))
        XCTAssertTrue(string(object(value["statusLine"])["command"]).contains("YMUX_AGY_HELPER"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
        var resumed = s; resumed.threadID = thread
        let args = try Coordinator.agyArguments(executable: fake.path, session: resumed)
        XCTAssertEqual(Array(args[2...3]), ["--conversation", thread])
        resumed.threadID = "unconfirmed"
        XCTAssertThrowsError(try Coordinator.agyArguments(executable: fake.path, session: resumed))
    }

    func testApprovalPreviewOnlyUsesSafeFields() {
        func fields(_ name: String, _ args: Object) -> Object {
            AgyHook.toolFields(["hookEventName": "PreToolUse", "stepIdx": 7, "workspacePaths": ["/here"],
                                "toolCall": ["name": name, "args": args], "lastUserInput": "not-for-the-card"])
        }
        let command = fields("run_command", ["CommandLine": "python3 -m unittest --password secret && cat private.txt",
                                              "toolSummary": "secret", "BypassSandbox": true])
        XCTAssertEqual(command["preview"] as? String, "Run python3 -m unittest (outside sandbox)")
        XCTAssertFalse(jsonText(command).contains("secret"))
        XCTAssertFalse(jsonText(command).contains("not-for-the-card"))
        XCTAssertEqual(fields("run_command", ["CommandLine": "TOKEN=secret curl --data secret"])["preview"] as? String, "Run command")
        XCTAssertEqual(fields("run_command", ["CommandLine": "bash -c 'echo secret'"])["preview"] as? String, "Run bash")
        XCTAssertEqual(fields("write_file", ["Path": "/here/src/foo.py", "Content": "secret"])["preview"] as? String, "Write file …/foo.py")
        XCTAssertEqual(fields("write_file", ["Path": "/here2/.git/info/exclude"])["preview"] as? String, "Write file …/.git/info/exclude (outside workspace)")
        for path in ["/here/secret.pem", "/here/.env", "/here/id_rsa", "/here/sk-abc", "/here/ghp_synthetic", "/here/foo\nBAD", "https://user:pass@example.com/a"] {
            XCTAssertEqual(fields("write_file", ["Path": path])["preview"] as? String, "Write file")
        }
        XCTAssertNil(fields("custom", ["content": "private", "Path": "/tmp/file"])["preview"])
        XCTAssertTrue(fields("bad\nraw", [:]).isEmpty)
    }

    @MainActor func testAgyApprovalsAndFullAnswerReachLeadAndEvidence() async throws {
        let f = try HibernationFixture(), c = f.c, id = f.worker, i = f.index(f.worker)
        defer { f.tearDown() }
        c.state.sessions[i].modelChoice = low
        c.state.sessions[i].threadID = thread
        c.claudePlugins[id] = f.root.appendingPathComponent("binding")
        c.claudeReady.insert(id)
        let connection = AgyConnection(tools: [])
        c.agySessions[id] = connection
        @discardableResult func request(_ op: String, _ fields: Object) async throws -> Object {
            try await c.terminalCLIRequest(id, operation: op, body: fields.merging(["binding": "binding"]) { old, _ in old })
        }
        func work() -> String { string(c.sessionInfo(f.session(id))["ownWork"]) }
        try await request("agy-hook", ["hookEventName": "PreInvocation", "conversationId": thread])
        connection.pendingSteer = "s"
        XCTAssertEqual(work(), "steer pending")
        connection.pendingSteer = nil
        connection.pendingPaste = "p"
        XCTAssertEqual(work(), "paste pending")
        connection.pendingPaste = nil
        var tool: Object = ["hookEventName": "PreToolUse", "conversationId": thread, "stepIdx": 7, "workspacePaths": [f.project],
                            "toolCall": ["name": "write_file", "args": ["Path": "/other/.git/info/exclude", "Content": "private"]]]
        var event = AgyHook.toolFields(tool)
        event["conversationId"] = thread
        event["hookEventName"] = "PreToolUse"
        let decision = try await request("agy-hook", event)
        XCTAssertNil(decision["decision"])
        XCTAssertEqual(work(), "tool in progress")
        try await request("agy-hook", ["hookEventName": "PreToolUse", "conversationId": thread, "stepIdx": 8, "tool": "read_file"])
        XCTAssertTrue(connection.approvalDetail.contains("Pending tools"))
        try await request("agy-hook", ["hookEventName": "PostToolUse", "conversationId": thread, "stepIdx": 8])
        try await request("agy-status", ["agent_state": "tool_use", "tool_confirmation_pending": true, "conversation_id": thread])
        let label = "Write file …/.git/info/exclude (outside workspace) · write_file"
        XCTAssertEqual(work(), "approval needed")
        XCTAssertEqual(c.attention.first?.params["tool"] as? String, label)
        XCTAssertTrue(c.state.supervisorUpdates?.last?.detail.contains(label) == true)
        for result in [c.sessionInfo(f.session(id)), c.sessionSummary(f.session(id))] {
            XCTAssertEqual((result["pendingAttention"] as? [[String: String]])?.first?["tool"], label)
        }
        tool["hookEventName"] = "PostToolUse"
        try await request("agy-hook", AgyHook.toolFields(tool).merging(["hookEventName": "PostToolUse", "conversationId": thread]) { old, _ in old })
        try await request("agy-status", ["agent_state": "working", "conversation_id": thread])
        XCTAssertTrue(c.attention.isEmpty)
        XCTAssertFalse(connection.approvalDetail.contains("exclude"))
        XCTAssertEqual(work(), "none reported")

        let logs = f.root.appendingPathComponent(thread + "/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let short = logs.appendingPathComponent("transcript.jsonl"), full = logs.appendingPathComponent("transcript_full.jsonl")
        let payload: Object = ["conversationId": thread, "transcriptPath": full.path]
        func row(_ content: String, status: String = "DONE") -> Data {
            Data((jsonText(["step_index": 3, "type": "PLANNER_RESPONSE", "status": status, "content": content, "thinking": "private"]) + "\n").utf8)
        }
        try row("start<truncated 1003 bytes>end").write(to: short)
        XCTAssertNil(AgyHook.lastAnswer(payload))
        XCTAssertEqual(AgyHook.lastAnswer(payload, allowAbbreviated: true), "start<truncated 1003 bytes>end")
        let report = String(repeating: "a", count: 2500) + "证据" + String(repeating: "b", count: 2500)
        try (row("previous") + row(report, status: "CANCELED")).write(to: full)
        XCTAssertNil(AgyHook.lastAnswer(payload))
        try (row("previous") + row(report)).write(to: full)
        XCTAssertNil(AgyHook.lastAnswer(["transcriptPath": full.path, "conversationId": UUID().uuidString]))
        XCTAssertEqual(AgyHook.lastAnswer(["conversationId": thread, "artifactDirectoryPath": f.root.appendingPathComponent(thread).path]), report)
        let answer = try XCTUnwrap(AgyHook.lastAnswer(payload))
        try await request("agy-hook", ["hookEventName": "Stop", "conversationId": thread, "answer": answer, "fullyIdle": true])
        try await request("agy-status", ["agent_state": "idle", "conversation_id": thread])
        XCTAssertEqual(c.state.supervisorUpdates?.last(where: { $0.kind == "Turn ended" })?.detail, report)
        let goal = try XCTUnwrap(c.state.goals?.first)
        let evidence = try XCTUnwrap(goal.workerEvidence?.last)
        let page = c.goalEvidencePage(goal, beforeID: "", limit: 1, entryID: evidence.id)
        XCTAssertEqual((page["entries"] as? [Object])?.first?["text"] as? String, report)
    }

    func testActiveGridDraftAndTerminalEscapes() throws {
        XCTAssertEqual(AgyInput.hasDraft("old > draft\n────────\n> \n────────\nymux"), false)
        let hint = "> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)"
        XCTAssertEqual(AgyInput.hasDraft("────────\n> Plan mode: research & plan only (shift+tab to cycle)\n────────"), false)
        XCTAssertEqual(AgyInput.hasDraft("────────\n> Accept-edits mode: file edits auto-appr...\n────────"), false)
        XCTAssertEqual(AgyInput.hasDraft("────────\n> Plan mode: my custom plan...\n────────"), true)
        XCTAssertEqual(AgyInput.hasDraft("────────\n\(hint)\n────────"), false)
        XCTAssertEqual(AgyInput.hasDraft("────────\n> Auto mode: edits & safe commands auto-approv...\n────────"), false)
        XCTAssertEqual(AgyInput.hasDraft("────────\n> Auto mode: custom input...\n────────"), true)
        XCTAssertEqual(AgyInput.hasDraft("────────\n\(hint)\n  more\n────────"), true)
        XCTAssertEqual(AgyInput.hasDraft("────────\n> typed\n────────"), true)
        XCTAssertEqual(AgyInput.hasDraft("────────\n> \n  draft\n────────"), true)
        XCTAssertNil(AgyInput.hasDraft("Starting…")); XCTAssertNil(AgyInput.hasDraft("──────\nApproval needed\n──────"))
        XCTAssertEqual(try AgyInput.paste("hello\n世界"), "\u{1b}[200~hello\n世界\u{1b}[201~\r")
        XCTAssertThrowsError(try AgyInput.paste("x\u{1b}[201~\r"))
    }

    @MainActor func testAvailabilityAndReadOnlyRefusal() async throws {
        let root = try temporary(), c = try Coordinator(directory: root), s = worker()
        c.agyConfigDirectory = root.appendingPathComponent("config")
        c.state.sessions = [s]
        XCTAssertFalse(c.canStartWork(provider: .agy))
        XCTAssertTrue(c.providerProblem(.agy)?.contains("ymuxd") == true)
        c.agyHelper = URL(fileURLWithPath: "/bin/sh"); c.state.settings.agyExecutable = root.appendingPathComponent("missing").path
        XCTAssertTrue(c.providerProblem(.agy)?.contains("isn't installed") == true)
        c.state.settings.agyExecutable = "/bin/sh"
        XCTAssertNoThrow(try c.validateAgySession(readOnly: false))
        XCTAssertThrowsError(try c.validateAgySession(readOnly: true)) { XCTAssertTrue($0.localizedDescription.contains("read-only")) }
        c.state.settings.modelCatalog = try AgyCatalog.parse("gemini-helium-low\tL")
        c.state.settings.allowedModels = [low]; c.state.settings.defaultModel = low
        do { _ = try await c.createSession(projectID: "fixture", title: "no", workspace: root.path, manager: false, readOnly: true); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("read-only")) }
        XCTAssertNil(c.sessionPromptBlocker(s))
        XCTAssertTrue(c.moveBlockers([], [s]).isEmpty)
        var readOnly = s; readOnly.modelChoice = ModelChoice(provider: .claude, model: "c", effort: "high")
        readOnly.readOnly = true
        c.state.sessions = [readOnly]
        do { try await c.changeModel(s.id, to: low); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("read-only")) }
        XCTAssertEqual(c.state.sessions, [readOnly]); XCTAssertTrue(c.state.receipts.isEmpty)
    }

    @MainActor func testArchivedWorkerReusesTheConfirmedConversationWithoutRefresh() async throws {
        for status in ["completed", "failed", "interrupted"] {
            let f = try HibernationFixture()
            defer { f.c.claudeTransport?.stop(); f.tearDown() }
            let executable = try cli(f.root), i = f.index(f.worker)
            f.c.agyHelper = executable
            f.c.agyConfigDirectory = f.root.appendingPathComponent("mock-global")
            f.c.state.settings.agyExecutable = executable.path
            f.c.state.sessions[i].modelChoice = low
            f.c.state.sessions[i].archived = true
            f.c.state.sessions[i].activity = "Unknown"
            f.c.state.sessions[i].threadID = thread
            f.c.state.sessions[i].reportedTurnID = "ended"
            f.c.state.sessions[i].reportedTurnStatus = status
            let revision = f.session(f.worker).revision
            let args: Object = ["session_id": f.worker, "goal_id": f.goal, "expected_revision": revision]
            let result = await f.c.executeTool(id: 1, params: [
                "threadId": f.session(f.lead).threadID, "callId": UUID().uuidString, "tool": "ymux_reuse_worker", "arguments": args
            ])
            XCTAssertEqual(result["success"] as? Bool, true, status)
            let reused = f.session(f.worker)
            XCTAssertFalse(reused.archived)
            XCTAssertEqual(reused.activity, "Idle")
            XCTAssertEqual(reused.revision, revision + 1)
            XCTAssertEqual(reused.threadID, thread)
            XCTAssertTrue(f.launches.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.c.agyConfigDirectory.path))
            let plan = try await f.c.terminalCLILaunchPlan(f.worker)
            XCTAssertEqual(Array(plan.arguments.prefix(4)), [executable.path, "--no-server", "--conversation", thread])
        }
    }

    @MainActor func testAgyDefaultManagersChatsAndStandalone() async throws {
        let root = try temporary(), c = try Coordinator(directory: root)
        c.agyHelper = try cli(root); c.agyConfigDirectory = root.appendingPathComponent("config")
        c.state.settings.agyExecutable = c.agyHelper!.path
        c.state.settings.modelCatalog = try AgyCatalog.parse("gemini-helium-low\tHelium (Low)")
        c.state.settings.allowedModels = [low]
        XCTAssertEqual(c.defaultModelChoice, low)
        c.state.settings.defaultModel = low
        XCTAssertEqual(try c.resolveModel(nil), low)
        XCTAssertEqual(c.modelOptions.first?["default"] as? Bool, true)
        XCTAssertNil(c.modelOptions.first?["workers_only"])
        c.projects = [Project(name: "A", path: root.path, workspaces: [])]
        let top = try await c.createSession(projectID: root.path, title: "Main", workspace: root.path, manager: true)
        XCTAssertEqual(c.view.topManager?.provider, .agy)
        let entry = c.recordDiscussionUserMessage(top, text: "first")
        XCTAssertNotNil(entry)
        let more = try c.newManagerConversation()
        XCTAssertNotEqual(more, top)
        let manager = try await c.startManagerIfNeeded(XCTUnwrap(c.view.goalManager(more)))
        XCTAssertTrue(manager.threadID.hasPrefix("agy-new-"))
        XCTAssertEqual(manager.provider, .agy)
        let goal = try c.createGoal(title: "Test", detail: "", projectIDs: [root.path], workState: .human, humanAction: "Review", modelChoice: low)
        XCTAssertEqual(goal.ownerModelChoice, low)
        let preflight = await c.movePreflight(goal.id)
        XCTAssertTrue(preflight.providers.contains("agy"))
        try c.setQuickChatProject(root.path)
        try await c.setQuickChatModel(low)
        let quick = try await c.quickChatSession()
        let side = try await c.sideChatSession(goal.id)
        let standalone = try await c.createStandaloneSession(projectID: root.path)
        XCTAssertTrue(c.view.session(quick)?.isQuickChat == true)
        XCTAssertTrue(c.view.session(side)?.isSideChat == true)
        XCTAssertTrue(c.view.session(standalone)?.isStandalone == true)
        let linked = root.appendingPathComponent("linked 'code'")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        c.projects[0].workspaces = [linked.path, linked.path, root.path, root.appendingPathComponent("missing").path, "/", "relative"]
        for id in [top, more, quick, side, standalone] {
            let session = try XCTUnwrap(c.view.session(id))
            XCTAssertEqual(session.modelChoice, low)
            var assigned = session
            assigned.intent = "Look at /usr/bin and /tmp"
            let args = try c.terminalCLIArguments(assigned)
            let dirs = args.indices.filter { args[$0] == "--add-dir" }.map { args[$0 + 1] }
            var expected = [FolderTrust.canonical(linked.path)]
            if id == top || id == more || id == quick {
                let folder = try XCTUnwrap(c.discussionAttachmentDirectory(id == quick ? .quickChat : .goalManager))
                XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
                expected.append(FolderTrust.canonical(folder.path))
            }
            XCTAssertEqual(dirs, expected)
            let settings = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(args.last).utf8)) as? Object)
            XCTAssertEqual(settings["trustedWorkspaces"] as? [String], [session.workspace] + expected)
            XCTAssertEqual(settings["allowNonWorkspaceAccess"] as? Bool, true)
            let names = Set(Coordinator.dynamicTools(for: session).map { string($0["name"]) })
            XCTAssertTrue(names.isSubset(of: Set(Coordinator.agyEagerTools)))
            XCTAssertEqual(names.contains("ymux_start_worker"), session.manager)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.agyConfigDirectory.path))
    }

    @MainActor func testReplacementAndFreshLeadKeepAgy() async throws {
        let f = try HibernationFixture(waitsForUser: true), c = f.c
        defer { f.tearDown() }
        c.agyHelper = try cli(f.root)
        c.agyConfigDirectory = f.root.appendingPathComponent("config")
        c.state.settings.agyExecutable = c.agyHelper!.path
        c.state.settings.modelCatalog = try AgyCatalog.parse("gemini-helium-low\tL")
        c.state.settings.allowedModels = [low]
        c.state.sessions[f.index(f.lead)].activity = "Idle"
        let goal = try XCTUnwrap(c.state.goals?.first)
        try c.replaceGoalOwner(goal.id, expectedRevision: goal.revision, modelChoice: low)
        try await c.ensureGoalOwner(goal.id)
        let replacement = try XCTUnwrap(c.goalOwner(XCTUnwrap(c.state.goals?.first)))
        XCTAssertEqual(replacement.modelChoice, low)
        XCTAssertNotEqual(replacement.id, f.lead)
        try c.requestFreshLead(goal.id, reason: "test replacement")
        try await c.ensureGoalOwner(goal.id)
        let fresh = try XCTUnwrap(c.goalOwner(XCTUnwrap(c.state.goals?.first)))
        XCTAssertNotEqual(fresh.id, replacement.id)
        XCTAssertEqual(fresh.modelChoice, low)
        XCTAssertEqual(f.session(f.worker).parentID, fresh.id)
        XCTAssertTrue(fresh.threadID.hasPrefix("agy-new-"))
        XCTAssertTrue(f.launches.isEmpty)
    }

    @MainActor func testPhonePromptsAreVerbatimAndDeduplicated() async throws {
        let f = try HibernationFixture(), c = f.c, id = f.worker
        defer { f.tearDown() }
        let terminal = FakeAgyTerminal()
        terminal.screen = "──────\n> \n──────"
        c.terminals = terminal
        c.agyHelper = try cli(f.root); c.agyConfigDirectory = f.root.appendingPathComponent("config")
        c.state.settings.agyExecutable = c.agyHelper!.path
        c.state.sessions[f.index(id)].modelChoice = low; c.state.sessions[f.index(id)].threadID = thread
        c.claudePlugins[id] = f.root.appendingPathComponent("binding")
        let connection = AgyConnection(tools: [])
        c.agySessions[id] = connection
        _ = try await c.terminalCLIRequest(id, operation: "agy-status", body: ["binding": "binding", "agent_state": "idle", "conversation_id": thread])
        _ = try await c.terminalCLIRequest(id, operation: "agy-linked", body: ["binding": "binding"])
        let service = HostService(model: c, ymuxVersion: "test")
        let hook: Object = ["binding": "binding", "hookEventName": "PreInvocation", "conversationId": thread]
        for busy in [false, true] {
            let text = busy ? "also check this" : "Hello\nfrom phone"
            let p = HostAPI.SessionPrompt(goalID: f.goal, sessionID: id, text: text, requestID: UUID().uuidString)
            let send = Task { try await service.sessionPrompt(p) }
            for _ in 0..<200 where busy ? connection.pendingSteer == nil : terminal.writes.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
            let value = try await c.terminalCLIRequest(id, operation: "agy-hook", body: hook)
            let result = try await send.value
            XCTAssertEqual(result.outcome, busy ? "steered" : "started")
            if busy { XCTAssertEqual((value["injectSteps"] as? [Object])?.first?["userMessage"] as? String, text) }
            else { XCTAssertEqual(terminal.writes, [try AgyInput.paste(text)]) }
            let again = try await service.sessionPrompt(p)
            XCTAssertTrue(again.duplicate)
            XCTAssertEqual(terminal.writes.count, 1)
            XCTAssertNil(connection.pendingSteer)
        }
    }

    @MainActor func testBusyAgyManagerSteersWithUpdatedContext() async throws {
        let root = try temporary(), c = try Coordinator(directory: root), terminal = FakeAgyTerminal()
        var s = worker()
        s.manager = true; s.threadID = thread; s.activity = "Running"; s.activeTurn = "current"
        c.agyHelper = try cli(root); c.agyConfigDirectory = root.appendingPathComponent("config")
        c.state.settings.agyExecutable = c.agyHelper!.path
        c.state.sessions = [s]; c.terminals = terminal
        let initial = c.terminalContext(s).text
        XCTAssertGreaterThan(initial.utf8.count, 1000)
        c.state.sessions[0].claudeHeldContext = HeldContext(threadID: thread, digest: Coordinator.contextDigest(initial))
        c.claudePlugins[s.id] = root.appendingPathComponent("binding")
        let connection = AgyConnection(tools: Coordinator.dynamicTools(for: s))
        c.agySessions[s.id] = connection; c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date()
        @discardableResult func hook(_ event: String, _ tool: String = "") async throws -> Object {
            try await c.terminalCLIRequest(s.id, operation: "agy-hook", body: ["binding": "binding", "hookEventName": event, "conversationId": thread, "tool": tool])
        }
        let approved = try await hook("PreToolUse", "mcp_ymux_ymux_start_worker")
        XCTAssertEqual(approved["decision"] as? String, "auto_approve")
        let foreign = try await hook("PreToolUse", "run_command")
        XCTAssertNil(foreign["decision"])
        try c.setGoalRoutingInstructions("Use project Lagoon")
        let service = HostService(model: c, ymuxVersion: "test")
        let send = Task { try await service.messageManager(.init(text: "please continue", requestID: UUID().uuidString, conversationID: s.id)).outcome }
        for _ in 0..<200 where connection.pendingSteer == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        let injected = try await hook("PreInvocation")
        let text = try XCTUnwrap((injected["injectSteps"] as? [Object])?.first?["userMessage"] as? String)
        XCTAssertTrue(text.contains("please continue"))
        XCTAssertTrue(text.contains("Use project Lagoon"))
        XCTAssertTrue(text.contains("<ymux-application-context>"))
        let result = try await send.value
        XCTAssertEqual(result, "steered")
        XCTAssertEqual(c.view.session(s.id)?.activeTurn, "current")
        XCTAssertTrue(terminal.writes.isEmpty)
        let updated = try XCTUnwrap(c.view.session(s.id))
        let again = Coordinator.agyPrompt(updated, ["text": "again", "context": c.terminalContext(updated).text, "promptContext": "transient note"])
        XCTAssertNil(again.context)
        XCTAssertTrue(again.text.contains("transient note"))
        XCTAssertFalse(again.text.contains("Use project Lagoon"))
    }

    @MainActor func testAgyLeadHibernationAndModelChangeResumeSameUUID() async throws {
        let f = try HibernationFixture(waitsForUser: true), c = f.c, id = f.lead, i = f.index(id)
        defer { c.claudeTransport?.stop(); f.tearDown() }
        let terminal = FakeAgyTerminal()
        c.terminals = terminal
        c.agyHelper = try cli(f.root); c.agyConfigDirectory = f.root.appendingPathComponent("config")
        c.state.settings.agyExecutable = c.agyHelper!.path
        c.state.settings.modelCatalog = try AgyCatalog.parse("gemini-helium-low\tL\ngemini-helium-high\tH")
        let high = ModelChoice(provider: .agy, model: "gemini-helium", effort: "high")
        c.state.settings.allowedModels = [low, high]
        c.state.sessions[i].modelChoice = low; c.state.sessions[i].threadID = thread
        c.state.sessions[i].activity = "Idle"; c.state.sessions[i].reportedTurnID = "done"; c.state.sessions[i].reportedTurnStatus = "completed"
        f.age([id])
        terminal.screen = "──────\n> \n──────"
        terminal.onStop = { [weak c] in c?.claudeTerminalExited($0) }
        terminal.onLaunch = { [weak c] session, args in
            let c = try XCTUnwrap(c)
            let binding = try XCTUnwrap(c.claudePlugins[session.id]?.lastPathComponent)
            let model = args[try XCTUnwrap(args.firstIndex(of: "--model")) + 1]
            let status: Object = ["binding": binding, "agent_state": "idle", "conversation_id": session.threadID, "model": ["id": model]]
            _ = try await c.terminalCLIRequest(id, operation: "agy-linked", body: ["binding": binding])
            if model == "gemini-helium-high" {
                var first = status
                first["model"] = ["id": "Gemini 3.5 Flash (High)"]
                _ = try await c.terminalCLIRequest(id, operation: "agy-status", body: first)
                Task {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    _ = try? await c.terminalCLIRequest(id, operation: "agy-status", body: status)
                }
            } else {
                _ = try await c.terminalCLIRequest(id, operation: "agy-status", body: status)
            }
            _ = try await c.terminalCLIRequest(id, operation: "poll", body: ["binding": binding, "threadId": session.threadID])
        }
        try await c.ensureTerminalCLI(id)
        let connection = try XCTUnwrap(c.agySessions[id])
        XCTAssertTrue(connection.tools.contains { string($0["name"]) == "ymux_start_worker" })
        connection.pendingSteer = "pending"
        XCTAssertTrue(c.hibernationBlockers(id, manual: true).contains { $0.kind == .commands })
        connection.pendingSteer = nil
        f.age([id])
        try await c.hibernateNow(id)
        XCTAssertTrue(f.session(id).isHibernated)
        try await c.wake(id)
        XCTAssertFalse(f.session(id).isHibernated)
        try await c.changeModel(id, to: high)
        XCTAssertEqual(terminal.launches.count, 3)
        for args in terminal.launches { XCTAssertEqual(Array(args.dropFirst().prefix(3)), ["--no-server", "--conversation", thread]) }
        XCTAssertTrue(terminal.launches.last?.contains("gemini-helium-high") == true)
        XCTAssertEqual(f.session(id).threadID, thread)
        XCTAssertEqual(f.session(id).modelChoice, high)
    }

    @MainActor func testCodexToAgyHandoffStartsFreshTUIWithCheckpointTool() async throws {
        let root = try temporary(), c = try Coordinator(directory: root), terminal = FakeAgyTerminal()
        defer { c.claudeTransport?.stop() }
        c.terminals = terminal
        c.agyHelper = try cli(root); c.agyConfigDirectory = root.appendingPathComponent("config")
        c.state.settings.agyExecutable = c.agyHelper!.path
        c.state.settings.modelCatalog = try AgyCatalog.parse("gemini-helium-low\tL")
        c.state.settings.allowedModels = [low]
        var s = Session(projectID: root.path, title: "Standalone", workspace: root.path)
        s.standalone = true; s.threadID = "previous-codex"; s.activity = "Idle"
        c.state.sessions = [s]
        terminal.onLaunch = { [weak c] session, args in
            let c = try XCTUnwrap(c)
            XCTAssertFalse(args.contains("--conversation"))
            let binding = try XCTUnwrap(c.claudePlugins[session.id]?.lastPathComponent)
            _ = try await c.terminalCLIRequest(session.id, operation: "agy-linked", body: ["binding": binding])
            _ = try await c.terminalCLIRequest(session.id, operation: "agy-status", body: ["binding": binding, "agent_state": "idle", "conversation_id": "", "model": ["id": "gemini-helium-low"]])
        }
        try await c.changeModel(s.id, to: low)
        let current = try XCTUnwrap(c.view.session(s.id))
        XCTAssertEqual(current.threadID, "agy-new-" + s.id)
        XCTAssertEqual(current.conversationHistory?.last?.threadID, s.threadID)
        XCTAssertTrue(c.terminalContext(current).text.contains("ymux_read_handoff"))
        XCTAssertEqual(c.agySessions[s.id]?.tools.map { string($0["name"]) }, ["ymux_read_handoff"])
        XCTAssertEqual(try c.readHandoff(current, args: [:])["thread_id"] as? String, s.threadID)
    }

    func testAgyCheckpointReplaysVisibleMessagesAndFailsClosed() throws {
        let root = try temporary(), fake = root.appendingPathComponent("history")
        var s = worker(); s.workspace = root.path
        func conversation() throws -> Object {
            try AgyCheckpoint.conversation(s, executable: fake.path, environment: ["PATH": "/usr/bin:/bin"])
        }
        XCTAssertTrue((try conversation()["messages"] as? [Object])?.isEmpty == true)
        s.threadID = thread
        XCTAssertThrowsError(try conversation())
        let text = String(repeating: "long user input", count: 1500)
        let events: [Object] = [
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": text + "\n\n<ymux-application-context>\nprivate\n</ymux-application-context>"]],
            ["sessionUpdate": "agent_thought_chunk", "content": ["text": "private"]],
            ["sessionUpdate": "tool_call", "name": "example", "rawInput": ["arg": 1], "_meta": "private"],
            ["sessionUpdate": "tool_call_update", "content": [["type": "content", "content": ["text": "result"]]]],
            ["sessionUpdate": "user_message_chunk", "content": ["text": "steer"]],
            ["sessionUpdate": "agent_message_chunk", "content": ["text": "answer"]]
        ]
        let replay = events.map { jsonText(["method": "session/update", "params": ["sessionId": thread, "update": $0]]) }.joined(separator: "\n")
        let script = """
        #!/bin/sh
        test "$1" = acp || exit 1
        read -r init
        case "$init" in *initialize*) echo '{"id":1,"result":{}}' ;; *) exit 2 ;; esac
        read -r load
        case "$load" in *\(thread)*) ;; *) exit 3 ;; esac
        cat <<'END'
        {"method":"session/update","params":{"sessionId":"wrong","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"private"}}}}
        \(replay)
        {"id":2,"result":{}}
        END
        """
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let result = try conversation()
        XCTAssertEqual(result["threadId"] as? String, thread)
        XCTAssertEqual((result["messages"] as? [Object])?.count, 5)
        let exported = jsonText(result)
        for part in [text, "example", "result", "steer", "answer"] { XCTAssertTrue(exported.contains(part)) }
        XCTAssertFalse(exported.contains("private"))
    }

    @MainActor func testToolsReadyTurnLifecycleSteerApprovalAndEsc() async throws {
        let root = try temporary(), c = try Coordinator(directory: root), s = worker(), terminal = FakeAgyTerminal()
        c.agyHelper = URL(fileURLWithPath: "/bin/sh"); c.agyConfigDirectory = root.appendingPathComponent("config")
        c.state.settings.agyExecutable = "/bin/sh"; c.state.sessions = [s]; c.terminals = terminal
        c.claudePlugins[s.id] = root.appendingPathComponent("binding")
        let connection = AgyConnection(tools: Coordinator.dynamicTools(for: s))
        c.agySessions[s.id] = connection
        @discardableResult func request(_ op: String, _ fields: Object = [:]) async throws -> Object {
            try await c.terminalCLIRequest(s.id, operation: op, body: fields.merging(["binding": "binding"]) { old, _ in old })
        }
        try await request("agy-status", ["agent_state": "idle", "conversation_id": ""])
        XCTAssertFalse(c.claudeIsConnected(s.id))
        let list = try await request("agy-tools")
        XCTAssertEqual((list["tools"] as? [Object])?.count, Coordinator.communicationTools.count)
        XCTAssertFalse(c.claudeIsConnected(s.id))
        try await request("agy-linked")
        XCTAssertTrue(c.claudeIsConnected(s.id))
        do { try await request("tool", ["name": "ymux_start_worker", "id": "bad", "arguments": Object()]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("not available")) }
        let oldIntent = c.state.sessions[0].intent, oldRevision = c.state.sessions[0].revision
        do { try await c.steer(s.id, text: "late steer"); XCTFail() } catch { XCTAssertTrue(error is NothingDelivered) }
        XCTAssertEqual(c.state.sessions[0].intent, oldIntent); XCTAssertEqual(c.state.sessions[0].revision, oldRevision)
        XCTAssertNil(connection.pendingSteer); XCTAssertTrue(terminal.writes.isEmpty)
        terminal.screen = "──────\n> draft\n──────"
        do { try await c.send(s.id, text: "no"); XCTFail() } catch { XCTAssertTrue(error is NothingDelivered) }
        XCTAssertEqual(terminal.reads, 1); XCTAssertTrue(terminal.writes.isEmpty)
        terminal.screen = "──────\n> \n──────"
        let first = Task { try await c.send(s.id, text: "first") }
        for _ in 0..<100 where terminal.writes.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(terminal.reads, 2)
        XCTAssertTrue(terminal.writes.first?.contains("<ymux-application-context>") == true)
        try await request("agy-hook", ["hookEventName": "SessionStart", "conversationId": thread])
        try await first.value
        XCTAssertEqual(c.state.sessions[0].threadID, thread); XCTAssertNil(c.state.sessions[0].previousThreadIDs)
        XCTAssertEqual(c.state.sessions[0].claudeHeldContext?.threadID, thread)
        let turn = try XCTUnwrap(c.state.sessions[0].activeTurn)
        try await request("agy-status", ["agent_state": "working", "conversation_id": thread,
                                         "model": ["id": "gemini-helium-high", "effort": "high"],
                                         "context_window": ["context_window_size": 10000 as Any, "used_percentage": 12.34]])
        XCTAssertEqual(c.state.sessions[0].contextTokens, 1234)
        XCTAssertEqual(c.state.sessions[0].modelChoice?.effort, "high")
        for name in ["run_command", "mcp_other_ymux_read_inbox", "mcp_ymux_ymux_start_worker", "mcp_ymux_ymux_read_inbox"] {
            let reply = try await request("agy-hook", ["hookEventName": "PreToolUse", "conversationId": thread, "tool": name])
            XCTAssertEqual(reply["decision"] as? String, name == "mcp_ymux_ymux_read_inbox" ? "auto_approve" : nil)
        }
        let steer = Task { try await c.steer(s.id, text: "change of plan") }
        for _ in 0..<100 where connection.pendingSteer == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        let injection = try await request("agy-hook", ["hookEventName": "PreInvocation", "conversationId": thread])
        XCTAssertEqual((injection["injectSteps"] as? [Object])?.first?["userMessage"] as? String, "The user submitted through ymux:\nchange of plan")
        try await steer.value
        XCTAssertEqual(c.state.sessions[0].activeTurn, turn); XCTAssertEqual(terminal.reads, 2)
        XCTAssertNil(connection.pendingSteer)
        XCTAssertNil(c.state.sessions[0].pendingClaudeInput)
        XCTAssertTrue(c.offerClaudeInput(s.id, ["threadId": thread, "turnId": turn]).isEmpty)
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
        let again = try await request("agy-hook", ["hookEventName": "PreInvocation", "conversationId": thread])
        XCTAssertNil(again["injectSteps"])
        try await request("agy-hook", ["hookEventName": "Stop", "conversationId": thread, "answer": "done", "fullyIdle": true])
        try await request("agy-status", ["agent_state": "idle", "conversation_id": thread])
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "completed")
        XCTAssertEqual(c.state.sessions[0].latestOutput, "done"); XCTAssertEqual(c.state.sessions[0].contextTokens, 1234)
        try await request("agy-hook", ["hookEventName": "PreInvocation", "conversationId": thread, "lastUserInput": "typed"])
        XCTAssertEqual(c.state.sessions[0].intent, "typed")
        let earlyIdle = Task { try await request("agy-status", ["agent_state": "idle", "conversation_id": thread]) }
        for _ in 0..<100 where !connection.idle { try await Task.sleep(nanoseconds: 5_000_000) }
        try await request("agy-hook", ["hookEventName": "Stop", "conversationId": thread, "answer": "late Stop", "fullyIdle": true])
        _ = try await earlyIdle.value
        XCTAssertEqual(c.state.sessions[0].latestOutput, "late Stop")
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "completed")
        try await request("agy-hook", ["hookEventName": "PreInvocation", "conversationId": thread, "lastUserInput": "another"])
        try await request("agy-status", ["agent_state": "tool_use", "tool_confirmation_pending": true, "conversation_id": thread])
        XCTAssertEqual(c.attention.first?.title, "Approval needed")
        let interrupt = Task { try await c.interrupt(s.id) }
        for _ in 0..<100 where !connection.interrupt { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(terminal.writes.last, "\u{1b}")
        try await request("agy-status", ["agent_state": "idle", "conversation_id": thread])
        try await interrupt.value
        XCTAssertTrue(c.attention.isEmpty); XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "interrupted")
        XCTAssertEqual(terminal.reads, 2); XCTAssertEqual(terminal.writes.count, 2)
        do { try await request("agy-status", ["agent_state": "idle", "conversation_id": UUID().uuidString]); XCTFail() } catch {}
        XCTAssertEqual(c.state.sessions[0].threadID, thread)
        c.claudeTerminalExited(s.id)
        XCTAssertNil(c.agySessions[s.id])
    }
}

@MainActor private final class FakeAgyTerminal: TerminalBackend {
    var reads = 0, writes = [String](), screen = ""
    func isRunning(_ id: String) -> Bool { true }
    var launches = [[String]]()
    var onLaunch: ((Session, [String]) async throws -> Void)?
    var onStop: ((String) -> Void)?
    func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws {
        guard let onLaunch else { XCTFail(); return }
        let args = try await plan().arguments
        launches.append(args)
        try await onLaunch(session, args)
    }
    func stop(_ id: String) { onStop?(id) }
    func stopAll() {}
    func activeScreenText(_ id: String) -> String? { reads += 1; return screen }
    func writeAgyInput(_ id: String, text: String) throws { writes.append(text) }
}
