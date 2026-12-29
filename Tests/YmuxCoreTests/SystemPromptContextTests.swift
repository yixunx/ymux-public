import XCTest
import YmuxProtocol
@testable import YmuxCore

/// Behavioral regression tests for #522: stable application context travels in each
/// provider's system/developer prompt and refreshes cleanly at idle turn boundaries
/// without polluting user messages or triggering false compaction resends.
@MainActor final class SystemPromptContextTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() {
        ClaudeCLICapabilities.clearCache()
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-522-\(name)-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        roots.append(dir)
        return dir
    }

    private func wait(_ description: String, _ check: () -> Bool) async throws {
        for _ in 0..<400 {
            if check() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }

    // MARK: - 1. Antigravity (ACP)

    func testAgySystemPromptInitialDeliveryDeferredWhileBusyIdleInPlaceRefreshAndCompaction() async throws {
        let dir = try tempDir("agy")
        let logFile = dir.appendingPathComponent("acp-log.jsonl")
        let cli = dir.appendingPathComponent("mock-agy-522")
        try Self.mockAgy522Script(logPath: logFile.path).write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        AgyCatalog.clearCache()
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); c.flushSaves() }
        c.state.settings.agyExecutable = cli.path
        c.agySettingsURL = dir.appendingPathComponent("settings.json")
        c.agyConfigDirectory = dir.appendingPathComponent("config")
        c.agyMCPDirectory = dir.appendingPathComponent("mcp")
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": dir.path]
        let choice = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
        c.state.settings.modelCatalog = [
            ModelCapability(provider: .agy, model: "gemini-helium", name: "Gemini Helium", efforts: ["low"], defaultEffort: "low", isDefault: false)
        ]
        c.state.settings.allowedModels = [choice]

        let projectDir = dir.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        var manager = Session(projectID: projectDir.path, title: "Goal manager", workspace: projectDir.path, manager: true)
        manager.modelChoice = choice
        manager.threadID = "agy-new-" + manager.id
        var lead = Session(projectID: projectDir.path, title: "Lead", workspace: projectDir.path, manager: true)
        lead.parentID = manager.id; lead.threadID = "lead-thread"
        var goal = Goal(managerID: lead.id, title: "Goal A"); goal.projectIDs = [projectDir.path]
        lead.coordinatorGoalID = goal.id
        c.state.sessions = [manager, lead]
        c.state.goals = [goal]
        c.projects = [Project(name: "meta", path: projectDir.path, workspaces: [])]
        try c.setGoalRoutingInstructions("ROUTE_ALPHA_522")

        // 1. Initial turn sends stable instructions via session/new _meta, NOT in session/prompt text.
        try await c.send(manager.id, text: "HOLD_TURN", caller: "human")
        try await wait("turn 1 active") { c.view.session(manager.id)?.activeTurn != nil }

        // 2. Edit routing instructions WHILE turn 1 is running, then steer:
        //    steer must NOT call session/load and must NOT embed stable instructions in wireText.
        try c.setGoalRoutingInstructions("ROUTE_BETA_522")
        _ = try await c.steerAgyTurn(manager.id, text: "FINISH_STEER", human: true)
        try await wait("turn 1 settled") { c.view.session(manager.id)?.activeTurn == nil }

        let beforeIdleLog = try Self.readJSONL(logFile)
        XCTAssertEqual(beforeIdleLog.filter { string($0["method"]) == "session/new" }.count, 1)
        XCTAssertEqual(beforeIdleLog.filter { string($0["method"]) == "session/load" }.count, 0, "Must not reload during active turn or steer")
        let newAppend = string(object(object(object(beforeIdleLog.first { string($0["method"]) == "session/new" }?["params"])["_meta"])["antigravity"])["systemPrompt"].flatMap { object($0)["append"] })
        XCTAssertTrue(newAppend.contains("ROUTE_ALPHA_522"))
        for promptReq in beforeIdleLog.filter({ string($0["method"]) == "session/prompt" }) {
            let promptText = (object(promptReq["params"])["prompt"] as? [Object] ?? []).map { string($0["text"]) }.joined()
            XCTAssertFalse(promptText.contains("ROUTE_ALPHA_522"), "Stable instructions must not appear in user prompt")
            XCTAssertFalse(promptText.contains("ROUTE_BETA_522"), "Steer must not inject changed stable instructions into user prompt")
            XCTAssertFalse(promptText.contains("<ymux-application-context>"))
        }

        // 3. Add transient manager inbox mail AND send next idle turn:
        //    must perform in-place session/load with ROUTE_BETA_522 on the SAME ACP process,
        //    NOT duplicate feed items from replay, and pass ONLY transient inbox mail in prompt.
        let acpBefore = try XCTUnwrap(c.agyACPSessions[manager.id])
        let feedCountBefore = c.liveOutput.feedState(for: manager.id).items.count
        _ = try c.sendMessage(from: lead.id, to: manager.id, text: "Need a decision")
        try await c.send(manager.id, text: "COMPACT_AND_REPLY", caller: "human")
        try await wait("turn 2 settled") { c.view.session(manager.id)?.activeTurn == nil && c.view.session(manager.id)?.latestOutput.contains("COMPACTED_OK") == true }

        XCTAssertTrue(c.agyACPSessions[manager.id] === acpBefore, "In-place session/load should reuse live ACP subprocess")
        let afterIdleLog = try Self.readJSONL(logFile)
        let loads = afterIdleLog.filter { string($0["method"]) == "session/load" }
        XCTAssertEqual(loads.count, 1, "Idle boundary should refresh via one in-place session/load")
        let loadAppend = string(object(object(object(loads[0]["params"])["_meta"])["antigravity"])["systemPrompt"].flatMap { object($0)["append"] })
        XCTAssertTrue(loadAppend.contains("ROUTE_BETA_522"))
        XCTAssertFalse(loadAppend.contains("messages from other sessions"), "Transient inbox prompt must not enter system prompt")

        let turn2Prompt = try XCTUnwrap(afterIdleLog.last { string($0["method"]) == "session/prompt" })
        let turn2Text = (object(turn2Prompt["params"])["prompt"] as? [Object] ?? []).map { string($0["text"]) }.joined()
        XCTAssertTrue(turn2Text.contains("1 messages from other sessions"), "Transient inbox summary stays per-turn")
        XCTAssertFalse(turn2Text.contains("ROUTE_BETA_522"), "Stable instructions stay out of turn wireText")

        // Replay during in-place refresh must not inject duplicate replay items into the feed.
        let feedItems = c.liveOutput.feedState(for: manager.id).items
        XCTAssertFalse(feedItems.contains { $0.text == "REPLAY_DUP_SHOULD_NOT_APPEAR" })
        XCTAssertGreaterThan(feedItems.count, feedCountBefore)

        // 4. Compaction in turn 2 must NOT invalidate appliedSystemPromptDigest or mark context lost,
        //    so turn 3 triggers ZERO additional session/load calls!
        XCTAssertNil(c.state.sessions[0].contextHistory?.loss, "Compaction must not mark system prompt as lost")
        c.state.sessions[0].readGuides = ReadGuides(threadID: c.state.sessions[0].threadID, topics: ["background_goals"])
        try await c.send(manager.id, text: "PLAIN_TURN", caller: "human")
        try await wait("turn 3 settled") { c.view.session(manager.id)?.activeTurn == nil && c.view.session(manager.id)?.latestOutput.contains("PLAIN_OK") == true }
        let finalLog = try Self.readJSONL(logFile)
        XCTAssertEqual(finalLog.filter { string($0["method"]) == "session/load" }.count, 1, "No session/load after compaction when stable instructions did not change")
    }

    // MARK: - 2. Codex (app-server)

    func testCodexDefersRefreshWhileBusyRefreshesOnIdleAndPreservesAcrossCompaction() async throws {
        let dir = try tempDir("codex")
        let wire = dir.appendingPathComponent("wire.jsonl")
        let peer = try WebSocketFixture(threadLifecycle: true, payloadLog: wire)
        defer { withExtendedLifetime(peer) {} }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.client.disconnect(); c.flushSaves() }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")

        var manager = Session(projectID: dir.path, title: "Goal manager", workspace: dir.path, manager: true)
        manager.threadID = "codex-mgr-522"
        manager.activity = "Idle"
        var lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true)
        lead.parentID = manager.id; lead.threadID = "codex-lead-522"
        var goal = Goal(managerID: lead.id, title: "G"); goal.projectIDs = [dir.path]
        lead.coordinatorGoalID = goal.id
        c.state.sessions = [manager, lead]
        c.state.goals = [goal]
        c.projects = [Project(name: "meta", path: dir.path, workspaces: [])]
        try c.setGoalRoutingInstructions("CODEX_ROUTE_V1")
        c.notePolicy(manager, threadID: manager.threadID)

        // 1. While running, edit routing instructions and steer:
        //    steer must NOT call thread/unsubscribe or thread/resume, and must NOT send ymux.session-policy.*
        c.state.sessions[0].activeTurn = "running-1"
        c.state.sessions[0].activity = "Running"
        try c.setGoalRoutingInstructions("CODEX_ROUTE_V2")
        _ = try c.sendMessage(from: lead.id, to: manager.id, text: "Transient mail")
        try await c.steer(manager.id, text: "Keep going")

        let afterSteer = try Self.readJSONL(wire)
        XCTAssertEqual(afterSteer.filter { string($0["method"]) == "thread/unsubscribe" }.count, 0)
        XCTAssertEqual(afterSteer.filter { string($0["method"]) == "thread/resume" }.count, 0)
        let steerReq = try XCTUnwrap(afterSteer.last { string($0["method"]) == "turn/steer" })
        let steerCtx = object(object(steerReq["params"])["additionalContext"])
        XCTAssertTrue(steerCtx.keys.filter { $0.hasPrefix("ymux.session-policy") }.isEmpty)
        XCTAssertNotNil(steerCtx["ymux.manager-inbox.000"], "Transient inbox stays in per-turn additionalContext")

        // 2. Turn ends -> next idle turn refreshes developerInstructions via thread/unsubscribe + thread/resume.
        c.state.sessions[0].activeTurn = nil
        c.state.sessions[0].activity = "Idle"
        _ = try await c.providerTurn(c.state.sessions[0], text: "Idle turn after routing change", human: true)

        let afterIdle = try Self.readJSONL(wire)
        let unsubs = afterIdle.filter { string($0["method"]) == "thread/unsubscribe" }
        let resumes = afterIdle.filter { string($0["method"]) == "thread/resume" }
        XCTAssertEqual(unsubs.count, 1)
        XCTAssertEqual(resumes.count, 1)
        XCTAssertTrue(string(object(resumes[0]["params"])["developerInstructions"]).contains("CODEX_ROUTE_V2"))
        XCTAssertFalse(string(object(resumes[0]["params"])["developerInstructions"]).contains("messages from other sessions"))
        let turnReq = try XCTUnwrap(afterIdle.last { string($0["method"]) == "turn/start" })
        XCTAssertTrue(object(object(turnReq["params"])["additionalContext"]).keys.filter { $0.hasPrefix("ymux.session-policy") }.isEmpty)

        // 3. Compaction clears seen markers / deliveredReads, but does NOT invalidate developerInstructions.
        c.state.sessions[0].seenDiscussion = SeenDiscussion(threadID: manager.threadID, goalID: goal.id, through: "e1", also: nil)
        c.state.sessions[0].readGuides = ReadGuides(threadID: manager.threadID, topics: ["review_comments"])
        c.deliveredReads[manager.threadID] = ["k": "v"]
        c.noteCodexCompaction(0, threadID: manager.threadID, turnID: "compact-1")
        XCTAssertNil(c.state.sessions[0].seenDiscussion)
        XCTAssertNil(c.state.sessions[0].readGuides)
        XCTAssertNil(c.deliveredReads[manager.threadID])
        XCTAssertTrue(c.threadHoldsPolicy(c.state.sessions[0]))

        _ = try await c.providerTurn(c.state.sessions[0], text: "Turn after compaction", human: true)
        let finalWire = try Self.readJSONL(wire)
        XCTAssertEqual(finalWire.filter { string($0["method"]) == "thread/resume" }.count, 1, "No redundant resume after compaction")
    }

    func testCodexLegacyViaTurnHistoryDecodesAndTriggersOneTimeRefresh() async throws {
        let dir = try tempDir("codex-legacy")
        let wire = dir.appendingPathComponent("wire.jsonl")
        let peer = try WebSocketFixture(threadLifecycle: true, payloadLog: wire)
        defer { withExtendedLifetime(peer) {} }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.client.disconnect(); c.flushSaves() }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")

        var lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true)
        lead.threadID = "legacy-codex-thread"
        lead.activity = "Idle"
        var goal = Goal(managerID: lead.id, title: "Legacy"); goal.projectIDs = [dir.path]
        lead.coordinatorGoalID = goal.id
        c.state.sessions = [lead]
        c.state.goals = [goal]

        // Simulate legacy state.json where policy was previously delivered viaTurn=true.
        let digest = Coordinator.fingerprint(c.currentInstructions(lead))
        let legacyJSON = #"{"held":{"threadID":"legacy-codex-thread","digest":"\#(digest)"},"viaTurn":true}"#
        c.state.sessions[0].contextHistory = try JSONDecoder().decode(ApplicationContextHistory.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(c.threadHoldsPolicy(c.state.sessions[0]), "Legacy viaTurn record must not count as confirmed developerInstructions")

        _ = try await c.providerTurn(c.state.sessions[0], text: "First turn on new build", human: true)
        XCTAssertTrue(c.threadHoldsPolicy(c.state.sessions[0]))
        XCTAssertEqual(c.state.sessions[0].contextHistory?.viaTurn, false)
        let log = try Self.readJSONL(wire)
        XCTAssertEqual(log.filter { string($0["method"]) == "thread/resume" }.count, 1)
    }

    // MARK: - 3. Pi Extension & Host Protocol

    func testPiUsesBeforeAgentStartSystemPromptSectionsAndCompactionPreservesStableContext() async throws {
        // Verify generated Pi extension uses before_agent_start structured sections and keeps user messages clean.
        let ext = TerminalCLITransport.piExtension
        XCTAssertTrue(ext.contains("pi.on('before_agent_start'"))
        XCTAssertTrue(ext.contains("event.systemPromptOptions.sections.ymux"))
        XCTAssertFalse(ext.contains("pi.on('message_start'"), "Old user-message context sniff should be removed")
        XCTAssertTrue(ext.contains("promptContextBlock(command.promptContext)"))
        XCTAssertTrue(ext.contains("promptContextBlock(value.promptContext)"))

        let dir = try tempDir("pi")
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.flushSaves() }
        var manager = Session(projectID: dir.path, title: "Pi manager", workspace: dir.path, manager: true)
        manager.modelChoice = ModelChoice(provider: .pi, model: "deepseek/deepseek-flash", effort: "off")
        manager.threadID = "pi-thread-522"
        c.state.sessions = [manager]
        c.claudePlugins[manager.id] = dir.appendingPathComponent("binding")
        try c.setGoalRoutingInstructions("PI_ROUTE_V1")

        // 1. ready delivers initial system context and digest.
        let ready1 = try await c.terminalCLIRequest(manager.id, operation: "ready", body: ["binding": "binding", "threadId": manager.threadID])
        let ctx1 = string(ready1["context"])
        let dig1 = string(ready1["contextDigest"])
        XCTAssertTrue(ctx1.contains("PI_ROUTE_V1"))
        XCTAssertEqual(dig1, Coordinator.contextDigest(ctx1))
        XCTAssertNil(ready1["appliedContextDigest"])

        // 2. poll with matching digest omits context; poll after routing edit delivers updated context.
        let pollSame = try await c.terminalCLIRequest(manager.id, operation: "poll", body: ["binding": "binding", "threadId": manager.threadID, "contextDigest": dig1])
        XCTAssertNil(pollSame["context"])

        _ = try await c.terminalCLIRequest(manager.id, operation: "context", body: [
            "binding": "binding", "threadId": manager.threadID, "text": ctx1, "receipt": "r1"
        ])
        XCTAssertEqual(c.state.sessions[0].claudeHeldContext?.digest, dig1)

        // 3. Compaction resets seen markers without clearing claudeHeldContext or marking context lost.
        c.state.sessions[0].readGuides = ReadGuides(threadID: manager.threadID, topics: ["goal_routing"])
        c.state.sessions[0].seenReview = SeenReview(threadID: manager.threadID, messages: ["m1"])
        _ = try await c.terminalCLIRequest(manager.id, operation: "context", body: [
            "binding": "binding", "threadId": manager.threadID, "compacted": true
        ])
        XCTAssertNil(c.state.sessions[0].readGuides)
        XCTAssertNil(c.state.sessions[0].seenReview)
        XCTAssertEqual(c.state.sessions[0].claudeHeldContext?.digest, dig1)
        XCTAssertNil(c.state.sessions[0].contextHistory?.loss)

        // 4. Editing routing instructions causes poll to deliver the updated system prompt context.
        try c.setGoalRoutingInstructions("PI_ROUTE_V2")
        let pollChanged = try await c.terminalCLIRequest(manager.id, operation: "poll", body: ["binding": "binding", "threadId": manager.threadID, "contextDigest": dig1])
        XCTAssertTrue(string(pollChanged["context"]).contains("PI_ROUTE_V2"))
        XCTAssertNotEqual(string(pollChanged["contextDigest"]), dig1)
    }

    // MARK: - 4. Claude Code System Prompt File, Capabilities & Idle Graceful Restart

    func testClaudeArgumentsWrite0600SystemPromptFileAndDetectCapabilities() throws {
        let dir = try tempDir("claude-args")
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.flushSaves() }
        c.state.settings.claudeExecutable = "/usr/bin/true"
        var manager = Session(projectID: dir.path, title: "Claude manager", workspace: dir.path, manager: true)
        manager.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
        manager.threadID = "cc-thread-1"
        c.state.sessions = [manager]
        let pluginDir = c.directory.appendingPathComponent("claude/\(manager.id)/conn-1")
        c.claudePlugins[manager.id] = pluginDir
        try c.setGoalRoutingInstructions("CLAUDE_ROUTE_FILE")

        // 1. Modern CLI: --append-system-prompt-file (0600 inside private connection dir) + --system-prompt-snapshot off.
        c.claudeCapabilitiesOverride = .modern
        let modernArgs = try c.claudeArguments(manager)
        let fileFlagIdx = try XCTUnwrap(modernArgs.firstIndex(of: "--append-system-prompt-file"))
        let promptPath = modernArgs[fileFlagIdx + 1]
        XCTAssertTrue(promptPath.hasPrefix(pluginDir.path), "Prompt file must live in private connection folder, not workspace")
        XCTAssertFalse(promptPath.hasPrefix(dir.path + "/workspace"))
        let content = try String(contentsOfFile: promptPath, encoding: .utf8)
        XCTAssertTrue(content.contains("CLAUDE_ROUTE_FILE"))
        let perms = (try FileManager.default.attributesOfItem(atPath: promptPath)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        let snapIdx = try XCTUnwrap(modernArgs.firstIndex(of: "--system-prompt-snapshot"))
        XCTAssertEqual(modernArgs[snapIdx + 1], "off")

        // 2. Older CLI fallback without file/snapshot flags: uses --append-system-prompt inline.
        let legacyCaps = ClaudeCLICapabilities.parseHelp("  --append-system-prompt <prompt>  Add text\n")
        XCTAssertFalse(legacyCaps.appendSystemPromptFile)
        XCTAssertFalse(legacyCaps.systemPromptSnapshot)
        c.claudeCapabilitiesOverride = legacyCaps
        let legacyArgs = try c.claudeArguments(manager)
        XCTAssertNil(legacyArgs.firstIndex(of: "--append-system-prompt-file"))
        XCTAssertNil(legacyArgs.firstIndex(of: "--system-prompt-snapshot"))
        let inlineIdx = try XCTUnwrap(legacyArgs.firstIndex(of: "--append-system-prompt"))
        XCTAssertTrue(legacyArgs[inlineIdx + 1].contains("CLAUDE_ROUTE_FILE"))

        // 3. Modern help detection (matching Claude Code 2.1.358 help output).
        let modernDetected = ClaudeCLICapabilities.parseHelp("  --append-system-prompt <prompt>\n  --append-system-prompt[-file]\n  --system-prompt-snapshot <on|off>\n")
        XCTAssertEqual(modernDetected, .modern)

        // 4. Plain standalone session without instructions emits no system-prompt flag.
        var plain = Session(projectID: dir.path, title: "Plain", workspace: dir.path, manager: false)
        plain.standalone = true
        plain.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
        plain.threadID = "cc-plain"
        c.state.sessions.append(plain)
        c.claudePlugins[plain.id] = c.directory.appendingPathComponent("claude/\(plain.id)/conn-2")
        c.claudeCapabilitiesOverride = .modern
        let plainArgs = try c.claudeArguments(plain)
        XCTAssertFalse(plainArgs.contains("--append-system-prompt-file"))
        XCTAssertFalse(plainArgs.contains("--append-system-prompt"))
        XCTAssertFalse(plainArgs.contains("--system-prompt-snapshot"))

        // 5. Claude plugin JS never appends stable context to user messages.
        XCTAssertFalse(TerminalCLITransport.plugin.contains("pendingContext"))
        XCTAssertFalse(TerminalCLITransport.plugin.contains("context-check"))
        XCTAssertTrue(TerminalCLITransport.plugin.contains("contextBlock(command.promptContext)"))
    }

    func testClaudeIdleGracefulRestartRefreshesSystemPromptPreservingModeAndWorkWithoutBreakingBusySessions() async throws {
        let dir = try tempDir("claude-refresh")
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.claudeTransport?.stop(); c.flushSaves() }
        c.claudeProjectsDirectory = dir.appendingPathComponent("projects")
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudeCapabilitiesOverride = .modern

        let workspace = dir.appendingPathComponent("ws")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        var manager = Session(projectID: workspace.path, title: "Claude manager", workspace: workspace.path, manager: true)
        manager.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")
        manager.threadID = "cc-refresh-thread"
        manager.reportedTurnID = "turn-0"
        manager.reportedTurnStatus = "completed"
        // Simulate saved CronCreate schedule (`ownWork`) that must survive restart.
        manager.claudeWork = ClaudeWorkRecord(
            threadID: manager.threadID,
            row: "row-1",
            schedules: [ClaudeSchedule(id: "cron-1", recurring: true, prompt: "check status")],
            unknown: []
        )
        c.state.sessions = [manager]
        c.projects = [Project(name: "ws", path: workspace.path, workspaces: [])]
        try c.setGoalRoutingInstructions("CC_ROUTE_V1")

        // Write a native transcript whose last row records `auto` permission mode (simulating
        // a managed plugin skipping `classic.Stop`, so mode comes from post-SIGHUP history).
        let projFolder = c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(workspace.path))
        try FileManager.default.createDirectory(at: projFolder, withIntermediateDirectories: true)
        let transcript = projFolder.appendingPathComponent("\(manager.threadID).jsonl")
        let transcriptContent = jsonText(["type": "user", "sessionId": manager.threadID, "message": ["role": "user", "content": "hi"]]) + "\n"
            + jsonText(["type": "permission-mode", "sessionId": manager.threadID, "permissionMode": "auto"]) + "\n"
        try transcriptContent.write(to: transcript, atomically: true, encoding: .utf8)

        var launchedArgs: [[String]] = []
        var readyWorkPayloads: [Object?] = []
        var hungUpCount = 0
        final class FakeClaudeBackend: TerminalBackend {
            var running: Set<String> = []
            var onLaunch: ((Session, LaunchPlan) async throws -> Void)?
            var onHangUp: ((String) -> Void)?
            unowned let model: Coordinator
            init(model: Coordinator) { self.model = model }
            func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws {
                let resolved = try await plan()
                running.insert(session.id)
                model.terminalStarted(session.id)
                try await onLaunch?(session, resolved)
            }
            func isRunning(_ id: String) -> Bool { running.contains(id) }
            func stop(_ id: String) { running.remove(id); model.terminalEnded(id, exit: nil) }
            func hangUp(_ id: String) { onHangUp?(id); running.remove(id); model.terminalEnded(id, exit: nil) }
            func stopAll() { for id in running { stop(id) } }
        }
        let backend = FakeClaudeBackend(model: c)
        c.terminals = backend
        backend.onHangUp = { _ in hungUpCount += 1 }
        backend.onLaunch = { [weak c] session, plan in
            guard let c else { return }
            launchedArgs.append(plan.arguments)
            let binding = try XCTUnwrap(c.claudePlugins[session.id]?.lastPathComponent)
            let ready = try await c.terminalCLIRequest(session.id, operation: "ready", body: [
                "binding": binding, "threadId": session.threadID, "features": ["quiesce", "cronList", "emptyPromptBox", "verbatim", "dialogs"]
            ])
            readyWorkPayloads.append(ready["work"] as? Object)
        }

        // Initial launch with CC_ROUTE_V1.
        try await c.ensureTerminalCLI(manager.id)
        XCTAssertEqual(launchedArgs.count, 1)
        let file1 = launchedArgs[0][launchedArgs[0].firstIndex(of: "--append-system-prompt-file")! + 1]
        XCTAssertTrue(try String(contentsOfFile: file1, encoding: .utf8).contains("CC_ROUTE_V1"))
        XCTAssertFalse(c.claudeNeedsSystemPromptRefresh(c.state.sessions[0]))

        // Edit routing instructions -> CC_ROUTE_V2.
        try c.setGoalRoutingInstructions("CC_ROUTE_V2")
        XCTAssertTrue(c.claudeNeedsSystemPromptRefresh(c.state.sessions[0]))

        // 1. If a background task is running, refresh defers (does NOT hang up!).
        c.claudeBackgroundTasks[manager.id] = ["running subagent"]
        try await c.refreshClaudeSystemPromptIfNeeded(manager.id)
        XCTAssertEqual(hungUpCount, 0, "Must not stop Claude while background tasks are running")
        c.claudeBackgroundTasks[manager.id] = nil

        // 2. If quiesce reports a non-empty prompt draft, refresh defers and releases quiesce!
        let deferTask = Task { try await c.refreshClaudeSystemPromptIfNeeded(manager.id) }
        try await wait("quiesce command queued") { c.claudeCommands[manager.id]?.first?["operation"] as? String == "quiesce" }
        let q1 = try XCTUnwrap(c.claudeCommands[manager.id]?.first)
        let b1 = try XCTUnwrap(c.claudePlugins[manager.id]?.lastPathComponent)
        _ = try await c.terminalCLIRequest(manager.id, operation: "ack", body: [
            "binding": b1, "threadId": manager.threadID, "id": string(q1["id"]),
            "result": ["idle": true, "draft": "user typing...", "compacting": false, "runningTools": 0, "queued": 0,
                       "tasks": [] as [String], "schedules": [] as [Object], "unknown": [ClaudeSessionWork.unfollowed], "surfaces": ["terminal"]]
        ])
        try await wait("release command queued") { c.claudeCommands[manager.id]?.first?["operation"] as? String == "release" }
        let rel = try XCTUnwrap(c.claudeCommands[manager.id]?.first)
        _ = try await c.terminalCLIRequest(manager.id, operation: "ack", body: ["binding": b1, "threadId": manager.threadID, "id": string(rel["id"]), "result": [:] as Object])
        try await deferTask.value
        XCTAssertEqual(hungUpCount, 0, "Must not stop Claude while user has a draft in prompt box")

        // 3. When idle with empty draft (even with `unfollowed` unknown work from skipped Stop hook!):
        //    gracefully hangs up (SIGHUP), relaunches with --resume + --permission-mode auto + updated CC_ROUTE_V2 file,
        //    preserves `ownWork` schedules in `ready`, and submits clean prompt!
        let turnTask = Task { try await c.providerTurn(c.state.sessions[0], text: "Hello V2", human: true) }
        try await wait("second quiesce command") { c.claudeCommands[manager.id]?.first?["operation"] as? String == "quiesce" }
        let q2 = try XCTUnwrap(c.claudeCommands[manager.id]?.first)
        _ = try await c.terminalCLIRequest(manager.id, operation: "ack", body: [
            "binding": b1, "threadId": manager.threadID, "id": string(q2["id"]),
            "result": ["idle": true, "draft": "", "compacting": false, "runningTools": 0, "queued": 0,
                       "tasks": [] as [String], "schedules": [] as [Object], "unknown": [ClaudeSessionWork.unfollowed], "surfaces": ["terminal"]]
        ])
        try await wait("prompt command on relaunched process") {
            launchedArgs.count == 2 && c.claudeCommands[manager.id]?.first?["operation"] as? String == "prompt"
        }
        let promptCmd = try XCTUnwrap(c.claudeCommands[manager.id]?.first)
        XCTAssertNil(promptCmd["context"], "Claude prompt command must not carry stable context")
        XCTAssertEqual(string(promptCmd["text"]), "Hello V2")
        let b2 = try XCTUnwrap(c.claudePlugins[manager.id]?.lastPathComponent)
        _ = try await c.terminalCLIRequest(manager.id, operation: "ack", body: [
            "binding": b2, "threadId": manager.threadID, "id": string(promptCmd["id"]), "result": ["turn": ["id": "turn-2"]]
        ])
        _ = try await turnTask.value

        XCTAssertEqual(hungUpCount, 1)
        XCTAssertEqual(launchedArgs.count, 2)
        let args2 = launchedArgs[1]
        XCTAssertTrue(args2.contains("--resume"))
        let modeIdx = try XCTUnwrap(args2.firstIndex(of: "--permission-mode"))
        XCTAssertEqual(args2[modeIdx + 1], "auto", "SIGHUP graceful refresh must preserve auto mode even without Stop hook")
        let file2 = args2[args2.firstIndex(of: "--append-system-prompt-file")! + 1]
        XCTAssertTrue(try String(contentsOfFile: file2, encoding: .utf8).contains("CC_ROUTE_V2"))
        XCTAssertFalse(c.claudeNeedsSystemPromptRefresh(c.state.sessions[0]))
        let restoredSchedules = (readyWorkPayloads.last ?? nil)?["schedules"] as? [Object] ?? []
        XCTAssertEqual(restoredSchedules.count, 1)
        XCTAssertEqual(string(restoredSchedules[0]["id"]), "cron-1", "ownWork schedules survive graceful refresh")
        XCTAssertEqual(c.state.sessions[0].contextHistory?.pending?.last?.report.reasons, ["The routing instructions were edited."])
    }

    // MARK: - Helpers

    private static func readJSONL(_ url: URL) throws -> [Object] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object }
    }

    private static func mockAgy522Script(logPath: String) -> String {
        """
        #!/usr/bin/python3
        import json, sys, uuid

        LOG = \(CodexHost.quote(logPath))
        if len(sys.argv) > 1 and sys.argv[1] == "--version":
            print("1.6.5")
            sys.exit(0)
        if len(sys.argv) > 1 and sys.argv[1] == "models":
            print("gemini-helium-low\\tGemini Helium (Low)")
            sys.exit(0)

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        sid = None
        held_id = None

        for line in sys.stdin:
            line = line.strip()
            if not line: continue
            msg = json.loads(line)
            with open(LOG, "a") as f:
                f.write(json.dumps(msg) + "\\n")
            m = msg.get("method")
            rid = msg.get("id")
            p = msg.get("params", {})
            if m == "initialize":
                send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1}})
            elif m == "session/new":
                sid = str(uuid.uuid4())
                send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid}})
            elif m == "session/load":
                sid = p.get("sessionId")
                send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "REPLAY_DUP_SHOULD_NOT_APPEAR"}}}})
                send({"jsonrpc": "2.0", "id": rid, "result": {}})
            elif m in ("session/set_config_option", "session/close"):
                send({"jsonrpc": "2.0", "id": rid, "result": {}})
            elif m == "session/prompt":
                text = "".join(x.get("text", "") for x in p.get("prompt", []))
                if "HOLD_TURN" in text:
                    held_id = rid
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Thinking"}}}})
                elif "FINISH_STEER" in text and held_id is not None:
                    send({"jsonrpc": "2.0", "id": held_id, "result": {"stopReason": "end_turn"}})
                    held_id = None
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "STEER_DONE"}}}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
                elif "COMPACT_AND_REPLY" in text:
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 80000, "size": 1000000}}})
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 10000, "size": 1000000}}})
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "COMPACTED_OK"}}}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
                else:
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "PLAIN_OK"}}}})
                    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        """
    }
}
