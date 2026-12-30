import XCTest
@testable import YmuxCore

final class AgentModelTests: XCTestCase {
    func testCatalogUsesProviderSpecificEffortsAndDeduplicatesClaudeAliases() {
        let codex = ModelCapability.codex([["model": "c1", "displayName": "Codex 1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "ultra"]], "defaultReasoningEffort": "low", "isDefault": true]])
        let claude = ModelCapability.claude([["value": "default", "resolvedModel": "a1", "supportedEffortLevels": ["high", "max"]], ["value": "opus", "resolvedModel": "a1", "supportedEffortLevels": ["high", "max"]], ["value": "small", "resolvedModel": "a2"]])
        XCTAssertEqual(codex.flatMap(\.choices).map(\.effort), ["low", "ultra"])
        XCTAssertEqual(claude.count, 2)
        XCTAssertEqual(claude[0].choices.map(\.effort), ["high", "max"])
        XCTAssertEqual(claude[1].choices.map(\.effort), [""])
        XCTAssertFalse(claude.flatMap(\.choices).contains { $0.effort == "ultra" })
    }
    @MainActor func testAllowlistRejectsUnsupportedAndDisabledChoices() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]]) + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        let choice = ModelChoice(provider: .claude, model: "a1", effort: "max")
        c.state.settings.allowedModels = [choice]
        XCTAssertEqual(c.availableModelChoices, [choice])
        XCTAssertEqual(try c.resolveModel(choice), choice)
        XCTAssertThrowsError(try c.resolveModel(ModelChoice(provider: .claude, model: "a1", effort: "ultra")))
        XCTAssertThrowsError(try c.resolveModel(ModelChoice(provider: .codex, model: "c1", effort: "low")))
    }
    /// #165: the New Goal chip names the model a goal without a choice gets.
    @MainActor func testDefaultModelChoiceIsWhatAnUnpinnedAgentGets() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]], "defaultReasoningEffort": "low"],
                                                               ["model": "c2", "supportedReasoningEfforts": [["reasoningEffort": "medium"]], "defaultReasoningEffort": "medium", "isDefault": true]])
            + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        c.state.settings.allowedModels = nil
        XCTAssertEqual(c.defaultModelChoice, ModelChoice(provider: .codex, model: "c2", effort: "medium"))
        XCTAssertEqual(c.defaultModelChoice?.shortLabel, "c2 · medium")
        let claude = ModelChoice(provider: .claude, model: "a1", effort: "max")
        c.state.settings.defaultModel = claude
        XCTAssertEqual(c.defaultModelChoice, claude)
        XCTAssertEqual(c.defaultModelChoice, try c.resolveModel(nil))
        c.state.settings.allowedModels = [ModelChoice(provider: .codex, model: "c1", effort: "low")]
        XCTAssertNil(c.defaultModelChoice, "a disabled Settings default can't start, so the chip falls back to plain \"Default model\"")
    }
    /// #273: what a Mac sends its remote hosts is its Settings → Models: the catalog's choices
    /// it turned off (none while everything is on) and its default.
    func testAMacSendsItsTurnedOffChoicesAndDefault() {
        var settings = Settings()
        settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]])
            + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        XCTAssertEqual(settings.modelsForRemoteHosts, ClientModelSettings(disabled: [], defaultModel: nil, enabledPi: [], enabledAgy: []), "everything on: nothing to turn off")
        let a1max = ModelChoice(provider: .claude, model: "a1", effort: "max")
        settings.allowedModels = [ModelChoice(provider: .codex, model: "c1", effort: "high"), a1max]
        settings.defaultModel = a1max
        XCTAssertEqual(settings.modelsForRemoteHosts.disabled, [ModelChoice(provider: .codex, model: "c1", effort: "low"), ModelChoice(provider: .claude, model: "a1", effort: "low")])
        XCTAssertEqual(settings.modelsForRemoteHosts.defaultModel, a1max)
    }
    /// #273: a remote host leaves out what its Mac turned off, for the Mac's New Goal and its own
    /// leads' `ymux_list_models` and workers alike, and starts work without a choice on the
    /// Mac's default. A model only the host has stays on; a default it can't run falls back.
    @MainActor func testARemoteHostFollowsItsMacsModelSettings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]], "defaultReasoningEffort": "low", "isDefault": true],
                                                               ["model": "c3", "supportedReasoningEfforts": [["reasoningEffort": "medium"]], "defaultReasoningEffort": "medium"]])
            + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        XCTAssertEqual(c.defaultModelChoice, ModelChoice(provider: .codex, model: "c1", effort: "low"), "before the Mac's settings: the host's own default")
        let c1low = ModelChoice(provider: .codex, model: "c1", effort: "low"), a1low = ModelChoice(provider: .claude, model: "a1", effort: "low")
        let a1max = ModelChoice(provider: .claude, model: "a1", effort: "max")
        c.state.settings.clientModels = ClientModelSettings(disabled: [c1low, a1low], defaultModel: a1max)
        XCTAssertEqual(c.availableModelChoices, [ModelChoice(provider: .codex, model: "c1", effort: "high"), ModelChoice(provider: .codex, model: "c3", effort: "medium"), a1max],
                       "c3 isn't in the Mac's catalog, so the Mac couldn't turn it off")
        XCTAssertFalse(c.modelOptionsForAgents.contains("\"low\""), "a lead's ymux_list_models leaves out what the Mac turned off")
        XCTAssertEqual(c.defaultModelChoice, a1max)
        XCTAssertEqual(try c.requestedModel([:]), a1max, "a worker started without a model gets the Mac's default")
        XCTAssertThrowsError(try c.resolveModel(c1low), "a turned-off choice can't be asked for")
        // A default this host can't run (not in its catalog) leaves the host's own.
        c.state.settings.clientModels = ClientModelSettings(disabled: [c1low], defaultModel: ModelChoice(provider: .codex, model: "c9", effort: "high"))
        XCTAssertEqual(c.defaultModelChoice, ModelChoice(provider: .codex, model: "c1", effort: "high"))
        XCTAssertNoThrow(try c.resolveModel(nil))
    }
    @MainActor func testTheDefaultModelIsInTheModelListNotInTheContext() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]], "defaultReasoningEffort": "low", "isDefault": true]])
            + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        c.state.settings.defaultModel = ModelChoice(provider: .claude, model: "a1", effort: "max")
        var lead = Session(projectID: "/p", title: "Lead", workspace: "/p", manager: true); lead.threadID = "lead"
        var worker = Session(projectID: "/p", title: "Worker", workspace: "/p"); worker.threadID = "worker"
        c.state.sessions = [lead, worker]
        let claude = c.claudeContext(lead)
        XCTAssertTrue(claude.contains("ymux_list_models"))
        XCTAssertTrue(claude.contains("marks the default, or omit all three to use the default"))
        XCTAssertFalse(claude.contains("a1"), "a change of the default must not change the context (#464)")
        XCTAssertFalse(claude.contains("\"provider\""), "the catalog itself stays behind ymux_list_models")
        XCTAssertFalse(claude.contains("c1"))
        // A worker has no ymux_list_models and starts no sessions.
        XCTAssertFalse(c.claudeContext(worker).contains("ymux_list_models"))
        func options() async throws -> Object {
            let response = await c.executeTool(id: 1, params: ["threadId": "lead", "callId": UUID().uuidString, "tool": "ymux_list_models", "arguments": [:] as Object])
            let text = string((response["contentItems"] as? [Object])?.first?["text"])
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
        }
        let list = try await options()
        XCTAssertEqual(jsonText(try XCTUnwrap(list["models"] as? [Object])), jsonText([
            ["provider": "codex", "model": "c1", "efforts": ["low", "high"]],
            ["provider": "claude", "model": "a1", "efforts": ["low", "max"]]
        ] as [Object]))
        XCTAssertEqual(list["default"] as? [String: String], ["provider": "claude", "model": "a1", "effort": "max"])
        c.state.settings.defaultModel = ModelChoice(provider: .codex, model: "c1", effort: "high")
        let changed = try await options()
        XCTAssertEqual(changed["default"] as? [String: String], ["provider": "codex", "model": "c1", "effort": "high"])
        XCTAssertEqual(c.claudeContext(lead), claude)
    }
    @MainActor func testPinnedModelAndHandoffReachStandaloneAndManagedTurns() {
        var s = Session(projectID: "/p", title: "Test", workspace: "/p")
        s.modelChoice = ModelChoice(provider: .codex, model: "c1", effort: "high")
        s.handoffContext = "Complete conversation at /private/checkpoint.json"
        for standalone in [true, false] {
            s.standalone = standalone
            let params = Coordinator.withSessionPolicy(["threadId": "t", "model": "wrong", "effort": "low"], session: s)
            XCTAssertEqual(string(params["model"]), "c1")
            XCTAssertEqual(string(params["effort"]), "high")
            XCTAssertEqual(string(object(object(params["additionalContext"])["ymux.handoff"])["value"]), s.handoffContext)
        }
    }
    @MainActor func testStaleClaudeBindingCannotChangeStateOrConsumeCommands() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        var session = Session(projectID: "/p", title: "Claude", workspace: "/p")
        session.modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low"); session.threadID = "thread"
        c.state.sessions = [session]; c.claudePlugins[session.id] = directory.appendingPathComponent("new-binding")
        c.claudeCommands[session.id] = [["id": "command", "operation": "prompt", "text": "work"]]
        do { _ = try await c.claudeRequest(session.id, operation: "poll", body: ["binding": "old-binding"]); XCTFail("Accepted stale terminal") } catch {}
        XCTAssertNil(c.claudeHeartbeats[session.id])
        let result = try await c.claudeRequest(session.id, operation: "poll", body: ["binding": "new-binding"])
        XCTAssertEqual(string(object(result["command"])["id"]), "command")
    }
    @MainActor func testClaudeProviderErrorIsNotReportedAsSuccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        var session = Session(projectID: "/p", title: "Claude", workspace: "/p")
        session.modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low")
        session.threadID = "thread"; session.activeTurn = "turn"; session.activity = "Running"
        c.state.sessions = [session]; c.claudePlugins[session.id] = directory.appendingPathComponent("binding")
        _ = try await c.claudeRequest(session.id, operation: "event", body: ["binding": "binding", "kind": "completed", "turnId": "turn", "reason": "error", "answer": ""])
        XCTAssertEqual(c.state.sessions[0].lastOutcome, "failed")
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
        XCTAssertNil(c.state.sessions[0].activeTurn)
        XCTAssertTrue(c.state.sessions[0].latestOutput.contains("inspect its terminal"))
    }
    @MainActor func testHandoffPaginationAndSessionIsolation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let c = try Coordinator(directory: directory)
        var session = Session(projectID: "/p", title: "History", workspace: "/p")
        let folder = directory.appendingPathComponent("handoffs/\(session.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("checkpoint.json")
        let original = String(repeating: "中文😀é", count: 5000)
        try original.write(to: file, atomically: true, encoding: .utf8)
        session.conversationHistory = [ConversationBinding(provider: .codex, threadID: "old", transcriptPath: file.path, time: Date())]
        var offset = 0, restored = ""
        repeat {
            let page = try c.readHandoff(session, args: ["offset": offset, "limit": 701])
            restored += string(page["text"])
            guard let next = page["next_offset"] as? Int else { break }
            XCTAssertGreaterThan(next, offset); offset = next
        } while true
        XCTAssertEqual(restored, original)
        XCTAssertThrowsError(try c.readHandoff(session, args: ["offset": -1]))
        XCTAssertThrowsError(try c.readHandoff(session, args: ["history_index": 1]))
        session.conversationHistory?[0].transcriptPath = directory.appendingPathComponent("another-session.json").path
        XCTAssertThrowsError(try c.readHandoff(session, args: [:]))
        c.state.settings.allowedModels = []
        XCTAssertThrowsError(try c.resolveModel(nil))
    }
    @MainActor func testUnstartedHandoffCanRecoverButDispatchedHandoffCannotBeReplaced() async throws {
        var session = Session(projectID: "/p", title: "Handoff", workspace: "/p")
        session.threadID = "empty-new-provider"; session.threadStartedAt = Date()
        session.handoffContext = "Preserved checkpoint"; session.intent = "Prior assignment"
        session.latestOutput = "Prior answer"; session.lastOutcome = "completed"
        XCTAssertTrue(session.canAttachTerminal)
        for hasReceipt in [false, true] {
            var starts = 0
            do {
                let result = try await ThreadRecovery.restore(session: session, hasReceipt: hasReceipt,
                    read: { throw YmuxError.message("thread not loaded") },
                    resume: { throw YmuxError.message("no rollout found") },
                    start: { starts += 1; return ["thread": ["id": "new"]] })
                XCTAssertFalse(hasReceipt); XCTAssertEqual(string(object(result["thread"])["id"]), "new")
            } catch { XCTAssertTrue(hasReceipt) }
            XCTAssertEqual(starts, hasReceipt ? 0 : 1)
        }
    }
    func testNewFieldsRoundTripAndLegacySessionDecodesAsCodex() throws {
        var s = Session(projectID: "/p", title: "Old", workspace: "/p")
        let old = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(old.provider, .codex); XCTAssertNil(old.modelChoice)
        s.modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "high")
        s.conversationHistory = [ConversationBinding(provider: .codex, threadID: "old", transcriptPath: "/checkpoint", time: Date())]
        let new = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(new.modelChoice, s.modelChoice); XCTAssertEqual(new.conversationHistory?.first?.threadID, "old")
    }

    @MainActor func testGroupingPreservesProviderOrderInterleavedEffortsAndEmptyEffort() {
        let rows = Coordinator.groupedModels([
            ModelChoice(provider: .pi, model: "shared", effort: ""),
            ModelChoice(provider: .claude, model: "shared", effort: "low"),
            ModelChoice(provider: .pi, model: "shared", effort: "high")
        ])
        XCTAssertEqual(rows.map { string($0["provider"]) }, ["pi", "claude"])
        XCTAssertEqual(rows.map { $0["efforts"] as? [String] }, [["", "high"], ["low"]])
    }
}
