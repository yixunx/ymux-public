import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class AgyACPTests: XCTestCase {
    private func wait(_ description: String = "condition", _ check: () -> Bool) async throws {
        for _ in 0..<400 {
            if check() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }

    /// Writes a self-contained mock `agy` executable (supports `--version`, `models`, and `acp`)
    /// so tests exercise real `AgyACPClient` stdio framing and real `TerminalCLITransport` HTTP MCP.
    nonisolated static func writeMockACP(in directory: URL) throws -> URL {
        let cli = directory.appendingPathComponent("mock-agy")
        try mockACPScript.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return cli
    }

    private func makeFixture() throws -> (HibernationFixture, URL) {
        AgyCatalog.clearCache()
        let f = try HibernationFixture()
        let cli = try Self.writeMockACP(in: f.root)
        let c = f.c
        c.state.settings.agyExecutable = cli.path
        c.agySettingsURL = f.root.appendingPathComponent("settings.json")
        c.agyConfigDirectory = f.root.appendingPathComponent("config")
        c.agyMCPDirectory = f.root.appendingPathComponent("mcp")
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": f.root.path]
        let choices = [
            ModelChoice(provider: .agy, model: "gemini-helium", effort: "low"),
            ModelChoice(provider: .agy, model: "gemini-helium", effort: "high")
        ]
        c.state.settings.modelCatalog = [
            ModelCapability(provider: .agy, model: "gemini-helium", name: "Gemini Helium", efforts: ["low", "high"], defaultEffort: "low", isDefault: false)
        ]
        c.state.settings.allowedModels = choices
        c.state.sessions[f.index(f.lead)].modelChoice = choices[0]
        c.state.sessions[f.index(f.lead)].threadID = "agy-new-" + f.lead
        c.state.sessions[f.index(f.worker)].modelChoice = choices[0]
        c.state.sessions[f.index(f.worker)].threadID = "agy-new-" + f.worker
        try c.persist()
        return (f, cli)
    }

    // MARK: - Catalog & Rules Unit Tests

    func testCatalogParsingAndCaching() throws {
        AgyCatalog.clearCache()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let countFile = root.appendingPathComponent("calls")
        let cli = root.appendingPathComponent("agy")
        let script = """
        #!/bin/sh
        echo x >> \(CodexHost.quote(countFile.path))
        case "$1" in
          --version) echo 1.6.4 ;;
          models) printf 'gemini-helium-low\\tGemini Helium (Low)\\ngemini-helium-high\\tGemini Helium (High)\\n' ;;
        esac
        """
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let env = ["PATH": "/usr/bin:/bin"]
        let first = try AgyCatalog.load(executable: cli.path, environment: env)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].efforts, ["low", "high"])
        let callsAfterFirst = (try String(contentsOf: countFile)).split(separator: "\n").count
        XCTAssertEqual(callsAfterFirst, 2)

        // Second call uses cache.
        _ = try AgyCatalog.load(executable: cli.path, environment: env)
        XCTAssertEqual((try String(contentsOf: countFile)).split(separator: "\n").count, 2)

        // Forced refresh queries again.
        _ = try AgyCatalog.load(executable: cli.path, environment: env, forceRefresh: true)
        XCTAssertEqual((try String(contentsOf: countFile)).split(separator: "\n").count, 4)
    }

    func testApprovalRuleSuggestionsMatchingAndChainedCommandGuard() {
        let simple = AgyApprovalRule.suggestions(toolName: "run_command", args: ["CommandLine": "git push origin feat/acp"])
        XCTAssertNil(simple.chainedWarning)
        XCTAssertTrue(simple.items.contains { $0.pattern == "command(git push origin)" })
        XCTAssertTrue(simple.items.contains { $0.pattern == "command(git push)" })
        XCTAssertTrue(simple.items.contains { $0.pattern == "command(=git push origin feat/acp)" })

        // Chained commands cannot become prefix rules.
        let chained = AgyApprovalRule.suggestions(toolName: "run_command", args: ["CommandLine": "git status && rm -rf /tmp/x"])
        XCTAssertNotNil(chained.chainedWarning)
        XCTAssertEqual(chained.items.map(\.pattern), ["command(=git status && rm -rf /tmp/x)"])

        let prefixRule = AgyApprovalRule(pattern: "command(git status)")
        XCTAssertTrue(prefixRule.matches(toolName: "run_command", args: ["CommandLine": "git status -sb"]))
        XCTAssertFalse(prefixRule.matches(toolName: "run_command", args: ["CommandLine": "git status && whoami"]))
        XCTAssertFalse(prefixRule.matches(toolName: "run_command", args: ["CommandLine": "git status2"]))
        XCTAssertEqual(prefixRule.agySettingsRule, "command(git status)")

        let exactRule = AgyApprovalRule(pattern: "command(=git push origin main)")
        XCTAssertTrue(exactRule.matches(toolName: "run_command", args: ["CommandLine": "git push origin main"]))
        XCTAssertFalse(exactRule.matches(toolName: "run_command", args: ["CommandLine": "git push origin dev"]))
        XCTAssertEqual(exactRule.agySettingsRule, "command(regex:^git push origin main$)")

        let mcpRule = AgyApprovalRule(pattern: "mcp(linear/*)")
        XCTAssertTrue(mcpRule.matches(toolName: "call_mcp_tool", args: ["ServerName": "linear", "ToolName": "create_issue"]))
        XCTAssertFalse(mcpRule.matches(toolName: "call_mcp_tool", args: ["ServerName": "github", "ToolName": "create_issue"]))
        XCTAssertEqual(mcpRule.agySettingsRule, "mcp(linear/*)")

        let fileRule = AgyApprovalRule(pattern: "write_file(/tmp/work/*)")
        XCTAssertTrue(fileRule.matches(toolName: "write_file", args: ["Path": "/tmp/work/sub/a.txt"]))
        XCTAssertFalse(fileRule.matches(toolName: "write_file", args: ["Path": "/tmp/other/a.txt"]))
        XCTAssertFalse(fileRule.matches(toolName: "edit_file", args: ["Path": "/tmp/work/a.txt"]))
    }

    func testSettingsSyncAndLegacyConfigCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. AgySettingsSync preserves unknown keys, dedupes, removes cleanly, refuses symlinks.
        let settings = root.appendingPathComponent("settings.json")
        try #"{"theme":"dark","permissions":{"allow":["read_file(/existing)"]}}"#.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertTrue(try AgySettingsSync.addAllowRule("command(git status)", to: settings))
        XCTAssertFalse(try AgySettingsSync.addAllowRule("command(git status)", to: settings))
        let afterAdd = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! Object
        XCTAssertEqual(afterAdd["theme"] as? String, "dark")
        XCTAssertEqual((afterAdd["permissions"] as? Object)?["allow"] as? [String], ["read_file(/existing)", "command(git status)"])

        XCTAssertTrue(try AgySettingsSync.removeAllowRule("command(git status)", from: settings))
        let afterRemove = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! Object
        XCTAssertEqual((afterRemove["permissions"] as? Object)?["allow"] as? [String], ["read_file(/existing)"])

        let link = root.appendingPathComponent("link-settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: settings)
        XCTAssertThrowsError(try AgySettingsSync.addAllowRule("command(ls)", to: link))

        // 2. AgyLegacyConfigCleanup removes ONLY ymux's $YMUX_AGY_HELPER entries and preserves user entries.
        let configDir = root.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let hooksJSON = """
        {
          "user_group": {"PreToolUse": [{"command": "echo user"}]},
          "ymux": {"PreToolUse": [{"hooks": [{"command": "exec \\"$YMUX_AGY_HELPER\\" hook"}]}]}
        }
        """
        let mcpJSON = """
        {
          "mcpServers": {
            "other": {"command": "/usr/bin/other", "args": []},
            "ymux": {"command": "/bin/sh", "args": ["-c", "exec \\"$YMUX_AGY_HELPER\\" mcp"]}
          }
        }
        """
        try hooksJSON.write(to: configDir.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
        try mcpJSON.write(to: configDir.appendingPathComponent("mcp_config.json"), atomically: true, encoding: .utf8)

        let cleaned = AgyLegacyConfigCleanup.removeLegacyEntries(in: configDir)
        XCTAssertEqual(Set(cleaned), ["hooks.json", "mcp_config.json"])
        let cleanHooks = try JSONSerialization.jsonObject(with: Data(contentsOf: configDir.appendingPathComponent("hooks.json"))) as! Object
        XCTAssertNil(cleanHooks["ymux"])
        XCTAssertNotNil(cleanHooks["user_group"])
        let cleanMCP = try JSONSerialization.jsonObject(with: Data(contentsOf: configDir.appendingPathComponent("mcp_config.json"))) as! Object
        let servers = cleanMCP["mcpServers"] as! Object
        XCTAssertNil(servers["ymux"])
        XCTAssertNotNil(servers["other"])
    }

    // MARK: - Live Mock ACP Lifecycle, HTTP MCP, Steps & Approvals

    func testACPConnectHTTPMCPAutoApprovalStepsDiffAndCompaction() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.lead
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }

        // Sending a turn starts ACP, initializes, registers HTTP MCP, calls ymux_list_projects over HTTP MCP
        // (auto-approved in <1ms), emits update_steps + edit_file diff + compaction token drop.
        try await c.send(id, text: "RUN_HTTP_MCP_AND_STEPS", caller: "human")
        try await wait("turn settled") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.reportedTurnStatus != nil
        }

        let session = try XCTUnwrap(c.view.session(id))
        XCTAssertEqual(session.reportedTurnStatus, "completed", "Unexpected outcome: \(session.lastOutcome)")
        XCTAssertNotNil(UUID(uuidString: session.threadID))
        XCTAssertTrue(session.latestOutput.contains("MCP_PROJECTS_OK"))
        XCTAssertTrue(c.attention.isEmpty, "Own HTTP MCP call must auto-approve without showing an approval card")

        let feed = c.liveOutput.feedState(for: id)
        XCTAssertEqual(feed.steps.count, 3)
        XCTAssertEqual(feed.steps.map(\.status), [.done, .inProgress, .pending])
        XCTAssertFalse(feed.items.contains { $0.text == "update_steps" }, "update_steps should populate steps bar without cluttering feed")
        XCTAssertTrue(feed.items.contains { $0.kind == .tool && $0.diffPath == "/tmp/demo.swift" && $0.diffNew == "let x = 2" })
        XCTAssertTrue(feed.items.contains { $0.kind == .compaction })
    }

    func testStaleStepsClearWhenMovingOnAndDoNotResurrectOnReplay() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.lead
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }
        c.hibernatesOnThisHost = true
        c.state.settings.hibernateIdleAgents = true
        if let gIdx = c.state.goals?.firstIndex(where: { $0.id == f.goal }) {
            c.state.goals?[gIdx].workState = GoalWorkState.human.rawValue
            c.state.goals?[gIdx].humanActions = ["Review"]
        }

        // 1. Turn 1 finishes with all steps terminal (done + skipped).
        try await c.send(id, text: "STEPS_ALL_DONE", caller: "human")
        try await wait("turn 1 done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("ALL_STEPS_DONE") == true
        }
        XCTAssertEqual(c.liveOutput.feedState(for: id).steps.map(\.status), [.done, .skipped])

        // 2. Starting a new turn on another topic clears the finished checklist immediately.
        try await c.send(id, text: "SIMPLE_ECHO", caller: "human")
        try await wait("turn 2 done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("ECHO:") == true
        }
        XCTAssertTrue(c.liveOutput.feedState(for: id).steps.isEmpty, "Completed steps from an earlier turn must clear when moving on")

        // 3. Turn 3 leaves an incomplete checklist (inProgress/pending); Turn 4 moves on without touching
        //    update_steps, so Turn 4 completion clears the abandoned checklist.
        try await c.send(id, text: "STEPS_INCOMPLETE", caller: "human")
        try await wait("turn 3 done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("STEPS_PARTIAL") == true
        }
        XCTAssertEqual(c.liveOutput.feedState(for: id).steps.map(\.status), [.done, .inProgress])

        try await c.send(id, text: "SIMPLE_ECHO_2", caller: "human")
        try await wait("turn 4 done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("ECHO:The user submitted") == true
        }
        XCTAssertTrue(c.liveOutput.feedState(for: id).steps.isEmpty, "Abandoned incomplete steps must clear after a subsequent turn completes without updating steps")

        // 4. Replaying history via session/load must not resurrect completed steps from earlier turns.
        let past = Date().addingTimeInterval(-600)
        c.state.sessions[f.index(id)].updatedAt = past
        c.state.receipts = []
        c.turnStartedAt[id] = past
        c.terminalStartedAt[id] = past
        c.viewedTerminals = { [] }
        try await c.hibernateNow(id)
        try await c.wake(id, for: .user)
        XCTAssertTrue(c.liveOutput.feedState(for: id).steps.isEmpty, "session/load replay must not resurrect finished checklists")
    }

    func testQuickChatAndGoalManagerWorkWithAgyWithoutCodex() async throws {
        let (f, _) = try makeFixture()
        let c = f.c
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }

        // Keep Codex disconnected and listed as default so `canStartNewWork` is false,
        // mirroring a Dev app or Codex-less Mac where Antigravity IS enabled.
        let codexChoice = ModelChoice(provider: .codex, model: "gpt-codex", effort: "low")
        let agyChoice = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
        c.state.settings.modelCatalog = [
            ModelCapability(provider: .codex, model: "gpt-codex", name: "Codex", efforts: ["low"], defaultEffort: "low", isDefault: true),
            ModelCapability(provider: .agy, model: "gemini-helium", name: "Gemini Helium", efforts: ["low", "high"], defaultEffort: "low", isDefault: false)
        ]
        c.state.settings.allowedModels = [codexChoice, agyChoice]
        c.state.settings.defaultModel = nil
        c.state.sessions = []
        c.state.goals = []
        try c.persist()

        XCTAssertFalse(c.view.canStartNewWork, "Default Codex is disconnected")
        XCTAssertTrue(c.view.canStartAnyWork, "Antigravity is enabled and ready, so Goal manager/worker creation must stay available")
        XCTAssertFalse(c.view.canStartQuickChat, "Quick chat without quickChatModel still follows disconnected default")

        // 1. Selecting Gemini for Quick chat enables Quick chat immediately and delivers replies.
        let proj = try XCTUnwrap(c.projects.first)
        try c.setQuickChatProject(proj.id)
        try await c.setQuickChatModel(agyChoice)
        XCTAssertTrue(c.view.canStartQuickChat)

        let outcome = try await c.messageQuickChat("QUICK_CHAT_PING")
        XCTAssertEqual(outcome, "sent")
        let quickID = try XCTUnwrap(c.quickChat?.id)
        try await wait("quick chat reply settled") {
            c.view.session(quickID)?.activeTurn == nil && c.quickChatDiscussion.contains { $0.authorID == quickID }
        }
        XCTAssertEqual(c.quickChat?.provider, .agy)
        XCTAssertTrue(c.quickChatDiscussion.contains { $0.authorID == quickID && $0.body.contains("ECHO:") })

        // 2. Switching an unused empty disconnected Codex quick chat to Gemini retires it cleanly.
        c.retireQuickChat(quickID)
        var staleCodexChat = Session(projectID: proj.id, title: "Quick chat", workspace: proj.path, manager: false)
        staleCodexChat.standalone = true
        staleCodexChat.quickChat = true
        staleCodexChat.modelChoice = codexChoice
        staleCodexChat.activity = "Unknown"
        c.state.sessions.append(staleCodexChat)
        c.state.quickChatDiscussion = nil
        c.state.settings.quickChatModel = codexChoice
        try c.persist()
        XCTAssertFalse(c.view.canStartQuickChat)
        try await c.setQuickChatModel(agyChoice)
        XCTAssertNil(c.quickChat, "Unused disconnected Codex quick chat should be retired so the next open starts fresh on Gemini")
        XCTAssertEqual(c.state.settings.quickChatModel, agyChoice)
        XCTAssertTrue(c.view.canStartQuickChat)

        // 3. Creating and messaging a Goal Manager on Antigravity works without Codex.
        let managerID = try await c.createSession(projectID: proj.id, title: "Goal manager", workspace: proj.path, manager: true, modelChoice: agyChoice)
        XCTAssertEqual(c.topManager?.id, managerID)
        XCTAssertEqual(c.topManager?.provider, .agy)
        _ = try await c.messageGoalManager("MANAGER_PING", conversationID: managerID)
        try await wait("goal manager reply settled") {
            c.view.session(managerID)?.activeTurn == nil && c.managerDiscussion.contains { $0.authorID == managerID }
        }
        XCTAssertTrue(c.managerDiscussion.contains { $0.authorID == managerID && $0.body.contains("ECHO:") })

        // 4. Starting a second Goal Manager conversation keeps the working Antigravity model instead of disconnected Codex.
        let secondManagerID = try c.newManagerConversation()
        XCTAssertEqual(c.view.session(secondManagerID)?.modelChoice, agyChoice)
    }

    func testNativeApprovalCascadeAndForeverRuleDualWrite() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.worker
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }

        try await c.send(id, text: "APPROVAL_CASCADE", caller: "human")
        try await wait("two pending approvals") {
            c.attention.filter { $0.sessionID == id && $0.method == "agy/requestPermission" }.count == 2
        }

        let first = try XCTUnwrap(c.attention.first { $0.sessionID == id })
        // Approving the first with a Forever prefix rule must auto-approve the second matching command too
        // and mirror into settings.json!
        try await c.answer(first, response: ["decision": "allow_forever", "rule": "command(git push)"])
        try await wait("both approvals resolved and turn done") {
            c.attention.isEmpty && c.view.session(id)?.activeTurn == nil && c.view.session(id)?.reportedTurnStatus == "completed"
        }

        XCTAssertEqual(c.state.settings.agyApprovalRules?.count, 1)
        XCTAssertEqual(c.state.settings.agyApprovalRules?.first?.syncedToSettings, true)
        let syncedData = try Data(contentsOf: c.agySettingsURL)
        let syncedObj = try JSONSerialization.jsonObject(with: syncedData) as! Object
        XCTAssertEqual((syncedObj["permissions"] as? Object)?["allow"] as? [String], ["command(git push)"])
        XCTAssertTrue(c.view.session(id)?.latestOutput.contains("CASCADE_BOTH_APPROVED") == true)
    }

    func testReadOnlySessionUsesPlanModeAndDeniesWrites() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.worker
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }
        c.state.sessions[f.index(id)].readOnly = true
        try c.persist()

        try await c.send(id, text: "TRY_WRITE_IN_READONLY", caller: "human")
        try await wait("read-only turn done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.reportedTurnStatus == "completed"
        }

        XCTAssertTrue(c.attention.isEmpty, "Read-only writes must be auto-denied without prompting")
        XCTAssertTrue(c.view.session(id)?.latestOutput.contains("WRITE_DENIED_PLAN_MODE") == true)
    }

    func testConcurrentSteerAndInterrupt() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.worker
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }

        // Start a long-running turn and steer into it; turn must stay running until the steer prompt resolves.
        try await c.send(id, text: "HOLD_FOR_STEER", caller: "human")
        try await wait("turn running") { c.view.session(id)?.activeTurn != nil }
        _ = try await c.steerTurn(id, text: "STEER_FINISH")
        try await wait("steered turn done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.reportedTurnStatus == "completed"
        }
        XCTAssertTrue(c.view.session(id)?.latestOutput.contains("STEERED_DONE") == true)

        // Start a turn blocked on approval, then interrupt -> clears approval and settles as interrupted.
        try await c.send(id, text: "APPROVAL_ONCE", caller: "human")
        try await wait("waiting on approval") { c.attention.contains { $0.sessionID == id } }
        try await c.interrupt(id)
        try await wait("interrupted") {
            c.attention.isEmpty && c.view.session(id)?.activeTurn == nil && c.view.session(id)?.reportedTurnStatus == "interrupted"
        }
    }

    func testZeroRestartModelSwitchHibernationAndLoadReplay() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.lead
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }
        c.hibernatesOnThisHost = true
        c.state.settings.hibernateIdleAgents = true
        if let gIdx = c.state.goals?.firstIndex(where: { $0.id == f.goal }) {
            c.state.goals?[gIdx].workState = GoalWorkState.human.rawValue
            c.state.goals?[gIdx].humanActions = ["Review result"]
        }

        try await c.send(id, text: "SIMPLE_ECHO", caller: "human")
        try await wait("first turn done") { c.view.session(id)?.activeTurn == nil && c.view.session(id)?.reportedTurnStatus == "completed" }

        let originalPID = try XCTUnwrap(c.agyACPSessions[id]?.client.processIdentifier)
        let high = ModelChoice(provider: .agy, model: "gemini-helium", effort: "high")
        try await c.changeModel(id, to: high)
        XCTAssertEqual(c.agyACPSessions[id]?.client.processIdentifier, originalPID, "Same-provider Antigravity switch must NOT restart the ACP process")
        XCTAssertEqual(c.view.session(id)?.modelChoice, high)

        // Age the session past idleTime (20 min) to verify auto-hibernation guards:
        // 1. A visible native feed (`viewedTerminals` contains id) must NOT auto-hibernate.
        let longAgo = Date().addingTimeInterval(-20 * 60)
        c.state.sessions[f.index(id)].updatedAt = longAgo
        c.state.receipts = []
        c.turnStartedAt[id] = longAgo
        c.terminalStartedAt[id] = longAgo
        c.viewedTerminals = { [id] }
        XCTAssertTrue(c.hibernationBlockers(id).contains { $0.kind == .viewed }, "Visible native feed must block auto-hibernation")

        // 2. Once no longer viewed, Hibernate Now succeeds.
        c.viewedTerminals = { [] }
        try await c.hibernateNow(id)
        XCTAssertTrue(c.view.session(id)?.isHibernated == true)
        XCTAssertNil(c.agyACPSessions[id])

        // 3. Waking loads the same UUID via session/load, replays history, and refreshes
        //    terminalStartedAt so hibernationTick does not immediately re-hibernate it.
        try await c.wake(id, for: .user)
        XCTAssertTrue(c.view.session(id)?.isHibernated == false)
        XCTAssertTrue(c.agyACPSessions[id]?.connected == true)
        XCTAssertTrue(c.liveOutput.feedState(for: id).items.contains { $0.kind == .assistant && $0.text == "REPLAYED_HISTORY_MSG" })
        XCTAssertTrue(c.hibernationBlockers(id).contains { $0.kind == .recentlyActive }, "Waking an Antigravity session must reset the 15-minute idle timer")
        c.hibernationTick()
        XCTAssertFalse(c.view.session(id)?.isHibernated == true, "Woken Antigravity session must not immediately re-hibernate on the next tick")
    }

    func testAgyCheckpointReplaysVisibleMessagesAndFailsClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try Self.writeMockACP(in: root)
        var s = Session(projectID: "p", title: "Agy", workspace: root.path)
        s.modelChoice = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
        s.threadID = UUID().uuidString.lowercased()
        let checkpoint = try AgyCheckpoint.conversation(s, executable: cli.path, environment: ["PATH": "/usr/bin:/bin"])
        let messages = try XCTUnwrap(checkpoint["messages"] as? [Object])
        XCTAssertTrue(messages.contains { string($0["role"]) == "user" })
        XCTAssertTrue(messages.contains { string($0["role"]) == "assistant" && string($0["content"]) == "REPLAYED_HISTORY_MSG" })
    }

    /// Opt-in live verification against the installed `agy` CLI (`gemini-helium-low`).
    /// Run with `YMUX_LIVE_AGY_ACP=1 swift test --filter AgyACPTests/testLiveAgyACPSmoke`.
    func testLiveAgyACPSmoke() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["YMUX_LIVE_AGY_ACP"] == "1", "Set YMUX_LIVE_AGY_ACP=1 for live agy verification")
        let agyPath = ProcessInfo.processInfo.environment["YMUX_LIVE_AGY_BIN"] ?? AgyCatalog.executable
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: agyPath), "agy binary not found at \(agyPath)")

        AgyCatalog.clearCache()
        let f = try HibernationFixture()
        let c = f.c, id = f.lead
        var createdConvID: String?
        defer {
            c.stopAllAgyACPSessions()
            c.claudeTransport?.stop()
            if let convID = createdConvID, UUID(uuidString: convID) != nil {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: agyPath)
                p.arguments = ["conversations", "clean", "--yes", convID]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
            }
            f.tearDown()
        }

        c.state.settings.agyExecutable = agyPath
        c.agySettingsURL = f.root.appendingPathComponent("settings.json")
        c.agyConfigDirectory = f.root.appendingPathComponent("config")
        c.agyMCPDirectory = f.root.appendingPathComponent("mcp")
        c.terminalEnvironment = ProcessInfo.processInfo.environment
        let low = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
        let med = ModelChoice(provider: .agy, model: "gemini-helium", effort: "medium")
        let catalog = try AgyCatalog.load(executable: agyPath, environment: ProcessInfo.processInfo.environment, forceRefresh: true)
        XCTAssertFalse(catalog.isEmpty)
        c.state.settings.modelCatalog = catalog
        c.state.settings.allowedModels = [low, med]
        c.state.sessions[f.index(id)].modelChoice = low
        c.state.sessions[f.index(id)].threadID = "agy-new-" + id
        c.hibernatesOnThisHost = true
        c.state.settings.hibernateIdleAgents = true
        if let gIdx = c.state.goals?.firstIndex(where: { $0.id == f.goal }) {
            c.state.goals?[gIdx].workState = GoalWorkState.human.rawValue
            c.state.goals?[gIdx].humanActions = ["Review live smoke"]
        }
        try c.persist()

        let prompt = """
        Do three quick steps in order:
        1. Call update_steps with 2 steps: "List projects" (in_progress) and "Reply" (pending).
        2. Call the ymux_list_projects tool on your ymux MCP server via call_mcp_tool (ServerName is shown under mcp_servers, ToolName is "ymux_list_projects", Arguments is {"toolSummary": "List projects"}).
        3. Call update_steps marking both steps done, then reply with exactly: LIVE_ACP_OK
        """
        try await c.send(id, text: prompt, caller: "human")
        // Give real LLM up to 90 seconds.
        for _ in 0..<1800 {
            if let s = c.view.session(id), s.activeTurn == nil, s.reportedTurnStatus != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let session = try XCTUnwrap(c.view.session(id))
        createdConvID = session.threadID
        XCTAssertNotNil(UUID(uuidString: session.threadID), "Expected real UUID conversation ID, got \(session.threadID)")
        XCTAssertEqual(session.reportedTurnStatus, "completed", "Outcome: \(session.lastOutcome)")
        XCTAssertTrue(c.attention.isEmpty, "Own HTTP MCP call should auto-approve without attention cards: \(c.attention)")
        XCTAssertTrue(session.latestOutput.contains("LIVE_ACP_OK"), "Output was: \(session.latestOutput)")
        XCTAssertGreaterThan(session.contextTokens ?? 0, 0, "Expected live usage_update context tokens")

        let feed = c.liveOutput.feedState(for: id)
        XCTAssertFalse(feed.items.isEmpty)
        XCTAssertFalse(feed.steps.isEmpty, "Expected update_steps to populate feed.steps")
        XCTAssertFalse(feed.items.contains { $0.text == "update_steps" }, "update_steps should not clutter feed items")

        // Zero-restart model switch
        let pidBefore = try XCTUnwrap(c.agyACPSessions[id]?.client.processIdentifier)
        try await c.changeModel(id, to: med)
        XCTAssertEqual(c.agyACPSessions[id]?.client.processIdentifier, pidBefore, "Model switch must not restart agy acp")

        // Real hibernation and session/load history replay
        let past = Date().addingTimeInterval(-600)
        c.state.sessions[f.index(id)].updatedAt = past
        c.state.receipts = []
        c.turnStartedAt[id] = past
        c.terminalStartedAt[id] = past
        c.viewedTerminals = { [] }
        try await c.hibernateNow(id)
        XCTAssertTrue(c.view.session(id)?.isHibernated == true)
        XCTAssertNil(c.agyACPSessions[id])

        try await c.wake(id, for: .user)
        XCTAssertTrue(c.view.session(id)?.isHibernated == false)
        XCTAssertEqual(c.view.session(id)?.threadID, createdConvID)
        XCTAssertTrue(c.agyACPSessions[id]?.connected == true)
        let replayed = c.liveOutput.feedState(for: id)
        XCTAssertTrue(replayed.items.contains { $0.kind == .assistant && $0.text.contains("LIVE_ACP_OK") }, "Expected replayed assistant message in feed")
    }

    // MARK: - Tool Output Extraction, File Preview & Full Output Cache

    func testExtractToolContentCoversRealACPPayloadsAndSafetyBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-tool-extract-\(UUID().uuidString)")
        let stepDir = root.appendingPathComponent(".system_generated/steps/24", isDirectory: true)
        try FileManager.default.createDirectory(at: stepDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Real agy acp large call_mcp_tool payload (`resource_link` + String `rawOutput`) with existing output.txt
        let largeFile = stepDir.appendingPathComponent("output.txt")
        let largePayload = "{\"goal\":\"ok\",\"payload\":\"" + String(repeating: "A", count: 16_000) + "\"}"
        try largePayload.write(to: largeFile, atomically: true, encoding: .utf8)
        let largeURI = "file://" + largeFile.path

        let mcpLargeUpdate: Object = [
            "sessionUpdate": "tool_call_update",
            "toolCallId": "call_mcp_large",
            "name": "call_mcp_tool",
            "status": "completed",
            "rawOutput": largeURI,
            "content": [[
                "type": "content",
                "content": [
                    "type": "resource_link",
                    "uri": largeURI,
                    "name": "mcp_tool_output",
                    "title": "Output stored at \(largeURI)"
                ] as Object
            ] as Object]
        ]
        let mcpLarge = Coordinator.extractToolContent(mcpLargeUpdate)
        XCTAssertEqual(mcpLarge.outputFile, largeFile.path)
        XCTAssertEqual(mcpLarge.outputFileBytes, largePayload.utf8.count)
        XCTAssertEqual(mcpLarge.outputTruncated, true)
        XCTAssertNil(mcpLarge.fullOutput, "On-disk outputFile avoids duplicating full text in RAM")
        XCTAssertEqual(mcpLarge.output?.count, Coordinator.agyToolOutputLimit)
        XCTAssertTrue(mcpLarge.output?.hasPrefix("{\"goal\":\"ok\"") == true)

        // 2. Small .system_generated output.txt containing the word "truncated" in content must NOT falsely flag truncated
        let smallStepDir = root.appendingPathComponent(".system_generated/steps/25", isDirectory: true)
        try FileManager.default.createDirectory(at: smallStepDir, withIntermediateDirectories: true)
        let smallFile = smallStepDir.appendingPathComponent("output.txt")
        let smallBody = "{\"note\":\"not actually truncated here\"}"
        try smallBody.write(to: smallFile, atomically: true, encoding: .utf8)
        let smallURI = "file://" + smallFile.path
        let mcpSmallFile = Coordinator.extractToolContent([
            "rawOutput": smallURI,
            "content": [[
                "type": "content",
                "content": ["type": "resource_link", "uri": smallURI, "name": "mcp_tool_output"] as Object
            ] as Object]
        ])
        XCTAssertEqual(mcpSmallFile.outputFile, smallFile.path)
        XCTAssertEqual(mcpSmallFile.output, smallBody)
        XCTAssertEqual(mcpSmallFile.outputFileBytes, smallBody.utf8.count)
        XCTAssertNil(mcpSmallFile.outputTruncated)

        // 3. Missing output.txt falls back cleanly to resource_link title and marks truncated
        let missingPath = root.appendingPathComponent(".system_generated/steps/99/output.txt").path
        let missingURI = "file://" + missingPath
        let mcpMissing = Coordinator.extractToolContent([
            "rawOutput": missingURI,
            "content": [[
                "type": "content",
                "content": ["type": "resource_link", "uri": missingURI, "title": "Output stored at \(missingURI)"] as Object
            ] as Object]
        ])
        XCTAssertEqual(mcpMissing.outputFile, missingPath)
        XCTAssertEqual(mcpMissing.output, "Output stored at \(missingURI)")
        XCTAssertEqual(mcpMissing.outputTruncated, true)
        XCTAssertNil(mcpMissing.outputFileBytes)

        // 4. Security: resource_link to a non-.system_generated file or symlink MUST NOT be auto-read into feed
        let secretFile = root.appendingPathComponent("secret.txt")
        try "TOP_SECRET_VALUE".write(to: secretFile, atomically: true, encoding: .utf8)
        let secretURI = "file://" + secretFile.path
        let secretExtracted = Coordinator.extractToolContent([
            "content": [[
                "type": "content",
                "content": ["type": "resource_link", "uri": secretURI, "title": "External file link"] as Object
            ] as Object]
        ])
        XCTAssertEqual(secretExtracted.outputFile, secretFile.path)
        XCTAssertEqual(secretExtracted.output, "External file link")
        XCTAssertFalse(secretExtracted.output?.contains("TOP_SECRET_VALUE") == true)

        let symlinkPath = smallStepDir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: secretFile)
        let symlinkURI = "file://" + symlinkPath.path
        let symlinkExtracted = Coordinator.extractToolContent([
            "content": [[
                "type": "content",
                "content": ["type": "resource_link", "uri": symlinkURI, "title": "Symlinked output"] as Object
            ] as Object]
        ])
        XCTAssertFalse(symlinkExtracted.output?.contains("TOP_SECRET_VALUE") == true)

        // 5. Real agy acp large run_command prose with trailing period after file:// URL and CRLF endings
        let cmdPreview = "The tool's output was truncated due to being too long. You can find the full output in a file at \(largeURI).\n\nHere is a preview:\n1\r\n2\r\n3\r\n"
        let cmdExtracted = Coordinator.extractToolContent([
            "rawOutput": ["output": cmdPreview, "exit_code": 0] as Object,
            "content": [["type": "content", "content": ["type": "text", "text": cmdPreview] as Object] as Object]
        ])
        XCTAssertEqual(cmdExtracted.outputFile, largeFile.path, "Trailing sentence period must be stripped")
        XCTAssertEqual(cmdExtracted.outputTruncated, true)
        XCTAssertEqual(cmdExtracted.outputFileBytes, largePayload.utf8.count)
        XCTAssertFalse(cmdExtracted.output?.contains("\r\n") == true, "CRLF should be normalized to LF")
        XCTAssertTrue(cmdExtracted.output?.contains("1\n2\n3\n") == true)

        // 6. Real agy acp large inline read_file (>12,000 chars, no outputFile) caches fullOutput
        let bigInline = "Showing lines 1-400 of 400\n" + String(repeating: "Line data 0123456789\n", count: 1_000)
        let readExtracted = Coordinator.extractToolContent([
            "rawOutput": bigInline,
            "content": [["type": "content", "content": ["type": "text", "text": bigInline] as Object] as Object]
        ])
        XCTAssertNil(readExtracted.outputFile)
        XCTAssertEqual(readExtracted.outputTruncated, true)
        XCTAssertEqual(readExtracted.outputTotalChars, bigInline.count)
        XCTAssertEqual(readExtracted.output?.count, Coordinator.agyToolOutputLimit)
        XCTAssertEqual(readExtracted.fullOutput, bigInline)

        // 7. False-positive guard: source code mentioning file:///... must NOT set outputFile
        let sourceCode = "let example = \"file:///tmp/not-an-output.txt\"\n"
        let codeExtracted = Coordinator.extractToolContent([
            "rawOutput": sourceCode,
            "content": [["type": "content", "content": ["type": "text", "text": sourceCode] as Object] as Object]
        ])
        XCTAssertNil(codeExtracted.outputFile)
        XCTAssertNil(codeExtracted.outputTruncated)
        XCTAssertEqual(codeExtracted.output, sourceCode)

        // 8. Invalid file:// URIs (host, traversal, query) must be rejected
        XCTAssertNil(Coordinator.validatedFileURIPath("file://evil.example/etc/passwd"))
        XCTAssertNil(Coordinator.validatedFileURIPath("file:///tmp/../etc/passwd"))
        XCTAssertNil(Coordinator.validatedFileURIPath("file:///tmp/out.txt?download=1"))
        XCTAssertEqual(Coordinator.validatedFileURIPath("file:///tmp/my%20dir/output.txt."), "/tmp/my dir/output.txt")

        // 9. rawOutput-only shapes: String, structured Object, Array, embedded resource, and empty {} with diff
        let stringRawOnly = Coordinator.extractToolContent(["rawOutput": "plain string result"])
        XCTAssertEqual(stringRawOnly.output, "plain string result")

        let objRawOnly = Coordinator.extractToolContent(["rawOutput": ["status": "ok", "count": 3] as Object])
        XCTAssertTrue(objRawOnly.output?.contains("\"count\" : 3") == true)

        let arrRawOnly = Coordinator.extractToolContent(["rawOutput": [["type": "text", "text": "item-1"] as Object, ["type": "text", "text": "item-2"] as Object]])
        XCTAssertEqual(arrRawOnly.output, "item-1\nitem-2")

        let embeddedResource = Coordinator.extractToolContent([
            "content": [["type": "content", "content": ["type": "resource", "resource": ["uri": smallURI, "text": "embedded text"] as Object] as Object] as Object]
        ])
        XCTAssertEqual(embeddedResource.outputFile, smallFile.path)
        XCTAssertEqual(embeddedResource.output, "embedded text")

        let emptyRawWithDiff = Coordinator.extractToolContent([
            "rawOutput": Object(),
            "content": [["type": "diff", "path": "/tmp/a.swift", "oldText": "a", "newText": "b"] as Object]
        ])
        XCTAssertEqual(emptyRawWithDiff.diffPath, "/tmp/a.swift")
        XCTAssertNil(emptyRawWithDiff.output, "Empty {} rawOutput alongside a diff must not render as '{}'")
    }

    func testBoundedToolOutputStoreAndTemporaryOutputWriter() throws {
        var store = AgyBoundedToolOutputStore()
        for i in 0..<35 {
            store.store("payload-\(i)", for: "item-\(i)")
        }
        XCTAssertNil(store.text(for: "item-0"), "Oldest items beyond maxItems must evict FIFO")
        XCTAssertNil(store.text(for: "item-4"))
        XCTAssertEqual(store.text(for: "item-5"), "payload-5")
        XCTAssertEqual(store.text(for: "item-34"), "payload-34")

        // UTF-8 safe prefix must not split multi-byte characters
        let chinese = Array("你好世界".utf8) // 12 bytes (3 bytes each)
        XCTAssertEqual(AgyToolOutputFiles.utf8SafePrefix(Array(chinese.prefix(5)), wasTruncated: true), "你")
        XCTAssertEqual(AgyToolOutputFiles.utf8SafePrefix(Array(chinese.prefix(6)), wasTruncated: true), "你好")

        // Temporary file export creates 0600 regular .txt and refuses symlink targets
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-temp-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let written = try AgyToolOutputFiles.writeTemporaryOutput("full text 内容", title: "Read big.txt", itemID: "tool:abc", in: root)
        XCTAssertEqual(written.pathExtension, "txt")
        XCTAssertEqual(try String(contentsOf: written, encoding: .utf8), "full text 内容")
        let attrs = try FileManager.default.attributesOfItem(atPath: written.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Replace target with symlink -> writer must refuse
        let target = root.appendingPathComponent("victim.txt")
        try "keep".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: written)
        try FileManager.default.createSymbolicLink(at: written, withDestinationURL: target)
        XCTAssertThrowsError(try AgyToolOutputFiles.writeTemporaryOutput("overwrite", title: "Read big.txt", itemID: "tool:abc", in: root))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep")
    }

    func testLiveAndReplayedToolOutputsPreserveMCPResultsAndFullInlineCache() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.lead
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }
        c.hibernatesOnThisHost = true
        c.state.settings.hibernateIdleAgents = true
        if let gIdx = c.state.goals?.firstIndex(where: { $0.id == f.goal }) {
            c.state.goals?[gIdx].workState = GoalWorkState.human.rawValue
            c.state.goals?[gIdx].humanActions = ["Review"]
        }

        // Write a real .system_generated/steps/24/output.txt inside fixture HOME for the mock ACP server to link.
        let stepDir = f.root.appendingPathComponent(".system_generated/steps/24", isDirectory: true)
        try FileManager.default.createDirectory(at: stepDir, withIntermediateDirectories: true)
        let savedFile = stepDir.appendingPathComponent("output.txt")
        let savedBody = "{\"goal\":\"ymux_read_goal_result\",\"blob\":\"" + String(repeating: "X", count: 14_500) + "\"}"
        try savedBody.write(to: savedFile, atomically: true, encoding: .utf8)

        try await c.send(id, text: "TOOL_OUTPUTS_DEMO:\(savedFile.path)", caller: "human")
        try await wait("tool outputs demo done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("TOOL_OUTPUTS_OK") == true
        }

        let liveItems = c.liveOutput.feedState(for: id).items
        let mcpItem = try XCTUnwrap(liveItems.first { $0.id == "tool:mcp-large-1" })
        XCTAssertEqual(mcpItem.title, "ymux_read_goal", "Follow-up tool_call_update omitting name/title must not overwrite title with 'Tool'")
        XCTAssertEqual(mcpItem.subtitle, "ymux_4efdf013")
        XCTAssertEqual(mcpItem.outputFile, savedFile.path)
        XCTAssertEqual(mcpItem.outputFileBytes, savedBody.utf8.count)
        XCTAssertEqual(mcpItem.outputTruncated, true)
        XCTAssertTrue(mcpItem.output?.hasPrefix("{\"goal\":\"ymux_read_goal_result\"") == true)

        let inlineItem = try XCTUnwrap(liveItems.first { $0.id == "tool:read-big-1" })
        XCTAssertNil(inlineItem.outputFile)
        XCTAssertEqual(inlineItem.outputTruncated, true)
        XCTAssertEqual(inlineItem.output?.count, Coordinator.agyToolOutputLimit)
        XCTAssertGreaterThan(inlineItem.outputTotalChars ?? 0, Coordinator.agyToolOutputLimit)
        let cachedFull = try XCTUnwrap(c.fullToolOutput(sessionID: id, itemID: "tool:read-big-1"))
        XCTAssertEqual(cachedFull.count, inlineItem.outputTotalChars)
        XCTAssertTrue(cachedFull.hasSuffix("END_MARKER"))

        // Hibernate & wake -> session/load replays both the resource_link MCP call and large inline tool call!
        let past = Date().addingTimeInterval(-600)
        c.state.sessions[f.index(id)].updatedAt = past
        c.state.receipts = []
        c.turnStartedAt[id] = past
        c.terminalStartedAt[id] = past
        c.viewedTerminals = { [] }
        try await c.hibernateNow(id)
        XCTAssertNil(c.fullToolOutput(sessionID: id, itemID: "tool:read-big-1"), "Closing ACP session clears full output cache")

        try await c.wake(id, for: .user)
        let replayedItems = c.liveOutput.feedState(for: id).items
        let replayedMCP = try XCTUnwrap(replayedItems.first { $0.id == "tool:replay-mcp-1" })
        XCTAssertEqual(replayedMCP.title, "ymux_read_goal")
        XCTAssertEqual(replayedMCP.outputFile, savedFile.path)
        XCTAssertTrue(replayedMCP.output?.hasPrefix("{\"goal\":\"ymux_read_goal_result\"") == true)

        let replayedInline = try XCTUnwrap(replayedItems.first { $0.id == "tool:replay-big-1" })
        XCTAssertEqual(replayedInline.outputTruncated, true)
        XCTAssertTrue(c.fullToolOutput(sessionID: id, itemID: "tool:replay-big-1")?.hasSuffix("REPLAY_END") == true)
    }

    func testManualCompactDeduplicatesAcrossNextTurnAndInTurnUsageDrops() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.lead
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }

        // 1. Build up context to 94k tokens.
        try await c.send(id, text: "BUILD_CONTEXT_94K", caller: "human")
        try await wait("context 94k built") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("CTX_94K_OK") == true
        }
        XCTAssertEqual(c.view.session(id)?.contextTokens, 94_000)

        // 2. Manual /compact where usage_update in the /compact turn does NOT drop yet (94.5k).
        let threadID = c.state.sessions[f.index(id)].threadID
        c.state.sessions[f.index(id)].seenDiscussion = SeenDiscussion(threadID: threadID, goalID: f.goal, through: "entry-before-compact")
        _ = try await c.promptAgySession(id, text: "/compact", steers: false)
        try await wait("manual compact turn 1 done") {
            c.view.session(id)?.activeTurn == nil && c.liveOutput.feedState(for: id).items.contains(where: { $0.kind == .compaction })
        }

        let afterManual = c.liveOutput.feedState(for: id).items.filter { $0.kind == .compaction }
        XCTAssertEqual(afterManual.count, 1)
        XCTAssertEqual(afterManual[0].title, "Context compacted")
        XCTAssertNil(afterManual[0].subtitle)
        XCTAssertEqual(afterManual[0].timestampKnown, true)
        XCTAssertNil(c.state.sessions[f.index(id)].contextHistory?.loss, "System-prompt application context survives /compact (#522)")
        XCTAssertNil(c.state.sessions[f.index(id)].seenDiscussion, "Delivered discussion memory must be cleared once on /compact")

        // Restore sentinel state to verify the delayed post-compaction usage drop does NOT forget delivered context a second time!
        c.state.sessions[f.index(id)].seenDiscussion = SeenDiscussion(threadID: threadID, goalID: f.goal, through: "sentinel-after-compact")

        // 3. Next normal turn reports post-compaction usage drop to 27k -> updates the existing compaction
        //    subtitle in place instead of appending a duplicate divider or re-invalidating context!
        try await c.send(id, text: "POST_COMPACT_DROP_27K", caller: "human")
        try await wait("post compact turn done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("POST_27K_OK") == true
        }
        let afterNextTurn = c.liveOutput.feedState(for: id).items.filter { $0.kind == .compaction }
        XCTAssertEqual(afterNextTurn.count, 1, "Delayed usage_update after /compact must update in place, never append a second compaction")
        XCTAssertEqual(afterNextTurn[0].subtitle, "94k → 27k tokens")
        XCTAssertNil(c.state.sessions[f.index(id)].contextHistory?.loss, "Delayed usage_update must not invalidate application context a second time")
        XCTAssertEqual(c.state.sessions[f.index(id)].seenDiscussion?.through, "sentinel-after-compact", "Delayed usage_update must not forget delivered context a second time")

        // 4. Subsequent genuine second auto-compaction (100k -> 25k) still triggers normally!
        try await c.send(id, text: "SECOND_AUTO_COMPACT", caller: "human")
        try await wait("second auto compact done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("AUTO_SECOND_OK") == true
        }
        let afterSecond = c.liveOutput.feedState(for: id).items.filter { $0.kind == .compaction }
        XCTAssertEqual(afterSecond.count, 2)
        XCTAssertEqual(afterSecond[1].subtitle, "100k → 25k tokens")

        // 5. Manual /compact where the drop (80k -> 20k) arrives INSIDE the /compact turn itself
        //    must still record exactly ONE compaction (not two when the turn completes).
        try await c.send(id, text: "BUILD_CONTEXT_80K", caller: "human")
        try await wait("context 80k built") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("CTX_80K_OK") == true
        }
        _ = try await c.promptAgySession(id, text: "/compact IN_TURN_DROP", steers: false)
        try await wait("in-turn manual compact done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("COMPACT_IN_TURN_OK") == true
        }
        let afterThird = c.liveOutput.feedState(for: id).items.filter { $0.kind == .compaction }
        XCTAssertEqual(afterThird.count, 3, "In-turn usage drop during /compact must not trigger a duplicate on turn completion")
        XCTAssertEqual(afterThird[2].subtitle, "80k → 20k tokens")
    }

    func testToolCallArgumentsPersistAcrossFollowUpUpdatesAndReplayHidesFakeTimestamps() async throws {
        let (f, _) = try makeFixture()
        let c = f.c, id = f.lead
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }
        c.hibernatesOnThisHost = true
        c.state.settings.hibernateIdleAgents = true
        if let gIdx = c.state.goals?.firstIndex(where: { $0.id == f.goal }) {
            c.state.goals?[gIdx].workState = GoalWorkState.human.rawValue
            c.state.goals?[gIdx].humanActions = ["Review"]
        }

        // 1. Live tool_call carries args, follow-up tool_call_update omits args -> arguments MUST survive!
        try await c.send(id, text: "TOOL_ARGS_PRESERVE", caller: "human")
        try await wait("tool args preserve done") {
            c.view.session(id)?.activeTurn == nil && c.view.session(id)?.latestOutput.contains("ARGS_PRESERVED_OK") == true
        }
        let liveItems = c.liveOutput.feedState(for: id).items
        XCTAssertTrue(liveItems.allSatisfy { $0.timestampKnown == true }, "Live streamed items must record known timestamps")

        let cmdItem = try XCTUnwrap(liveItems.first { $0.id == "tool:args-cmd-1" })
        XCTAssertNotNil(cmdItem.arguments)
        XCTAssertTrue(cmdItem.arguments!.contains("CommandLine: swift test --filter AgyACPTests"))
        XCTAssertTrue(cmdItem.arguments!.contains("BypassSandbox: false"))
        XCTAssertTrue(cmdItem.arguments!.contains("WaitMsBeforeAsync: 5000"))
        XCTAssertEqual(cmdItem.output, "All passed")

        // 2. Hibernate & wake -> session/load replay without protocol timestamps MUST mark timestampKnown = false
        let past = Date().addingTimeInterval(-600)
        c.state.sessions[f.index(id)].updatedAt = past
        c.state.receipts = []
        c.turnStartedAt[id] = past
        c.terminalStartedAt[id] = past
        c.viewedTerminals = { [] }
        try await c.hibernateNow(id)
        try await c.wake(id, for: .user)

        let replayedItems = c.liveOutput.feedState(for: id).items
        XCTAssertFalse(replayedItems.isEmpty)
        XCTAssertTrue(replayedItems.allSatisfy { $0.timestampKnown == false && !$0.hasKnownTimestamp },
                      "session/load replay items without protocol timestamps must never claim known timestamps")

        // 3. Protocol-supplied timestamp (future-proofing) is parsed accurately even during replay.
        let parsed = Coordinator.resolveAgyUpdateTimestamp(["timestamp": "2026-12-28T14:30:05Z"], replayingHistory: true)
        XCTAssertTrue(parsed.known)
        XCTAssertEqual(parsed.date.timeIntervalSince1970, 1798468205, accuracy: 1.0)
        let missing = Coordinator.resolveAgyUpdateTimestamp(["sessionUpdate": "agent_message_chunk"], replayingHistory: true)
        XCTAssertFalse(missing.known)
    }

    // MARK: - Self-Contained Python Mock ACP Server

    nonisolated private static let mockACPScript = #"""
#!/usr/bin/python3
import json, sys, time, urllib.request, uuid

if len(sys.argv) > 1 and sys.argv[1] == "--version":
    print("1.6.4")
    sys.exit(0)
if len(sys.argv) > 1 and sys.argv[1] == "models":
    print("gemini-helium-low\tGemini Helium (Low)")
    print("gemini-helium-high\tGemini Helium (High)")
    sys.exit(0)

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def mcp_post(server, body):
    headers = {"Content-Type": "application/json"}
    for h in server.get("headers", []):
        headers[h["name"]] = h["value"]
    req = urllib.request.Request(server["url"], data=json.dumps(body).encode(), headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=5) as resp:
        raw = resp.read()
        return resp.status, (json.loads(raw.decode()) if raw else None)

sid = None
mcp_server = None
mode = "auto"
held_prompt_id = None
pending_perm_state = {}

def wait_perm_reply(expected_ids):
    replies = {}
    while len(replies) < len(expected_ids):
        line = sys.stdin.readline()
        if not line:
            break
        msg = json.loads(line)
        if msg.get("method") == "session/cancel":
            return {"cancelled": True}
        if "id" in msg and msg["id"] in expected_ids:
            replies[msg["id"]] = msg.get("result", {}).get("outcome", {}).get("optionId", "deny")
    return replies

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params", {})

    if method == "initialize":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1}})
    elif method == "session/new":
        sid = str(uuid.uuid4())
        servers = params.get("mcpServers", [])
        mcp_server = servers[0] if servers else None
        send({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": sid}})
    elif method == "session/load":
        sid = params.get("sessionId")
        servers = params.get("mcpServers", [])
        mcp_server = servers[0] if servers else None
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "Earlier user prompt"}}}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
            "sessionUpdate": "tool_call", "toolCallId": "st-old", "name": "update_steps", "status": "completed", "kind": "other",
            "args": {"steps": [{"title": "Old step", "status": "done"}]}
        }}})
        import os
        saved_path = os.path.join(os.environ.get("HOME", ""), ".system_generated", "steps", "24", "output.txt")
        if os.path.exists(saved_path):
            uri = "file://" + saved_path
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "replay-mcp-1", "name": "call_mcp_tool", "status": "completed", "kind": "execute",
                "args": {"ServerName": "ymux_4efdf013", "ToolName": "ymux_read_goal", "Arguments": {}},
                "rawOutput": uri,
                "content": [{"type": "content", "content": {"type": "resource_link", "uri": uri, "name": "mcp_tool_output", "title": "Output stored at " + uri}}]
            }}})
            big_replay = ("R" * 13000) + "REPLAY_END"
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "replay-big-1", "name": "read_file", "status": "completed", "kind": "read",
                "args": {"Path": "/tmp/big.txt"},
                "rawOutput": big_replay,
                "content": [{"type": "content", "content": {"type": "text", "text": big_replay}}]
            }}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "REPLAYED_HISTORY_MSG"}, "messageId": "replay-1"}}})
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/set_config_option":
        if params.get("configId") == "mode":
            mode = params.get("value", "auto")
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/close":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/cancel":
        if held_prompt_id is not None:
            send({"jsonrpc": "2.0", "id": held_prompt_id, "result": {"stopReason": "cancelled"}})
            held_prompt_id = None
    elif method == "session/prompt":
        text = "".join(p.get("text", "") for p in params.get("prompt", []))
        if "STEER_FINISH" in text and held_prompt_id is not None:
            send({"jsonrpc": "2.0", "id": held_prompt_id, "result": {"stopReason": "end_turn"}})
            held_prompt_id = None
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "STEERED_DONE"}, "messageId": "m-steer"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "HOLD_FOR_STEER" in text:
            held_prompt_id = req_id
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Working on long task..."}}}})
        elif "RUN_HTTP_MCP_AND_STEPS" in text:
            # 1. Exercise update_steps
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "st1", "name": "update_steps", "status": "completed", "kind": "other",
                "args": {"steps": [{"title": "Inspect", "status": "done"}, {"title": "Patch", "status": "in_progress"}, {"title": "Verify", "status": "pending"}]}
            }}})
            # 2. Exercise edit_file diff content
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call_update", "toolCallId": "ed1", "name": "edit_file", "status": "completed", "kind": "edit",
                "args": {"Path": "/tmp/demo.swift"},
                "content": [{"type": "diff", "path": "/tmp/demo.swift", "oldText": "let x = 1", "newText": "let x = 2"}]
            }}})
            # 3. Ask permission for own HTTP MCP server -> must auto-approve
            srv_name = mcp_server["name"]
            send({"jsonrpc": "2.0", "id": "perm-mcp", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "mcp1", "name": "call_mcp_tool", "kind": "execute", "title": "MCP ymux_list_projects",
                             "args": {"ServerName": srv_name, "ToolName": "ymux_list_projects", "Arguments": {}}},
                "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]
            }})
            rep = wait_perm_reply({"perm-mcp"})
            assert rep.get("perm-mcp") == "allow", f"expected auto-approve, got {rep}"
            # 4. Call HTTP MCP server over real loopback transport
            st0, r0 = mcp_post(mcp_server, {"jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": {}})
            assert st0 == 200 and r0["error"]["code"] == -32601
            st1, r1 = mcp_post(mcp_server, {"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}})
            assert st1 == 200 and "result" in r1
            st2, _ = mcp_post(mcp_server, {"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
            assert st2 == 202
            st3, r3 = mcp_post(mcp_server, {"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}})
            assert st3 == 200 and any(t["name"] == "ymux_list_projects" for t in r3["result"]["tools"])
            st4, r4 = mcp_post(mcp_server, {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "ymux_list_projects", "arguments": {}}})
            assert st4 == 200 and not r4["result"].get("isError", False)
            # 5. Simulate compaction token drop (80k -> 12k)
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 80000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 12000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "MCP_PROJECTS_OK"}, "messageId": "m-mcp"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "APPROVAL_ONCE" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "st-app", "name": "update_steps", "status": "completed", "kind": "other",
                "args": {"steps": [{"title": "Push branch", "status": "in_progress"}]}
            }}})
            send({"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "cmd-1", "name": "run_command", "kind": "execute", "title": "git push origin main",
                             "args": {"CommandLine": "git push origin main", "BypassSandbox": True, "toolSummary": "Push main branch"}},
                "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]
            }})
            rep = wait_perm_reply({"perm-1"})
            if rep.get("cancelled"):
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "cancelled"}})
            else:
                out = "APPROVED_OK" if rep.get("perm-1") == "allow" else "DENIED_OK"
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": out}, "messageId": "m-app"}}})
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "APPROVAL_CASCADE" in text:
            send({"jsonrpc": "2.0", "id": "perm-c1", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "c1", "name": "run_command", "kind": "execute", "title": "git push origin feat",
                             "args": {"CommandLine": "git push origin feat", "toolSummary": "Push feature branch"}},
                "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]
            }})
            send({"jsonrpc": "2.0", "id": "perm-c2", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "c2", "name": "run_command", "kind": "execute", "title": "git push origin tags",
                             "args": {"CommandLine": "git push origin tags", "toolSummary": "Push tags"}},
                "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]
            }})
            rep = wait_perm_reply({"perm-c1", "perm-c2"})
            out = "CASCADE_BOTH_APPROVED" if (rep.get("perm-c1") == "allow" and rep.get("perm-c2") == "allow") else f"UNEXPECTED:{rep}"
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": out}, "messageId": "m-cas"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "STEPS_ALL_DONE" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "st-all-done", "name": "update_steps", "status": "completed", "kind": "other",
                "args": {"steps": [{"title": "Step A", "status": "done"}, {"title": "Step B", "status": "skipped"}]}
            }}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ALL_STEPS_DONE"}, "messageId": "m-steps-done"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "STEPS_INCOMPLETE" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "st-partial", "name": "update_steps", "status": "completed", "kind": "other",
                "args": {"steps": [{"title": "Step 1", "status": "done"}, {"title": "Step 2", "status": "in_progress"}]}
            }}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "STEPS_PARTIAL"}, "messageId": "m-steps-partial"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "TOOL_OUTPUTS_DEMO:" in text:
            path = text.split("TOOL_OUTPUTS_DEMO:", 1)[1].splitlines()[0].strip()
            uri = "file://" + path
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "mcp-large-1", "name": "call_mcp_tool", "status": "in_progress", "kind": "execute",
                "args": {"ServerName": "ymux_4efdf013", "ToolName": "ymux_read_goal", "Arguments": {}}
            }}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call_update", "toolCallId": "mcp-large-1", "status": "completed",
                "rawOutput": uri,
                "content": [{"type": "content", "content": {"type": "resource_link", "uri": uri, "name": "mcp_tool_output", "title": "Output stored at " + uri}}]
            }}})
            big_text = ("L" * 13500) + "END_MARKER"
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "read-big-1", "name": "read_file", "status": "completed", "kind": "read",
                "args": {"Path": "/tmp/big.txt"},
                "rawOutput": big_text,
                "content": [{"type": "content", "content": {"type": "text", "text": big_text}}]
            }}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "TOOL_OUTPUTS_OK"}, "messageId": "m-tools"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "BUILD_CONTEXT_94K" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 94000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "CTX_94K_OK"}, "messageId": "m-94k"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "BUILD_CONTEXT_80K" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 80000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "CTX_80K_OK"}, "messageId": "m-80k"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "/compact IN_TURN_DROP" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 20000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "COMPACT_IN_TURN_OK"}, "messageId": "m-cmp-in"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif text.strip().lower().startswith("/compact"):
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 94500, "size": 1048576}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "POST_COMPACT_DROP_27K" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 27000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "POST_27K_OK"}, "messageId": "m-27k"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "SECOND_AUTO_COMPACT" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 100000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 25000, "size": 1048576}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "AUTO_SECOND_OK"}, "messageId": "m-auto2"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "TOOL_ARGS_PRESERVE" in text:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call", "toolCallId": "args-cmd-1", "name": "run_command", "status": "in_progress", "kind": "execute",
                "args": {"CommandLine": "swift test --filter AgyACPTests", "BypassSandbox": False, "WaitMsBeforeAsync": 5000, "toolSummary": "Run ACP tests"}
            }}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {
                "sessionUpdate": "tool_call_update", "toolCallId": "args-cmd-1", "status": "completed",
                "rawOutput": "All passed"
            }}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ARGS_PRESERVED_OK"}, "messageId": "m-args"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        elif "TRY_WRITE_IN_READONLY" in text:
            send({"jsonrpc": "2.0", "id": "perm-ro", "method": "session/request_permission", "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "ro1", "name": "write_file", "kind": "edit", "title": "Write secret.txt",
                             "args": {"Path": "/tmp/secret.txt", "Content": "nope"}},
                "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]
            }})
            rep = wait_perm_reply({"perm-ro"})
            out = "WRITE_DENIED_PLAN_MODE" if (mode == "plan" and rep.get("perm-ro") == "deny") else f"FAIL:{mode}:{rep}"
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": out}, "messageId": "m-ro"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
        else:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ECHO:" + text[:40]}, "messageId": "m-echo"}}})
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
"""#
}
