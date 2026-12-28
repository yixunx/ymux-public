import XCTest
@testable import YmuxCore

final class PiHarnessTests: XCTestCase {
    func testModelDiscoveryKeepsVendorAndUsesInstalledPiThinkingLevels() throws {
        let models: [Object] = [
            ["provider": "moonshotai", "id": "kimi-k2.6", "name": "Kimi", "reasoning": true],
            ["provider": "google", "id": "gemini", "reasoning": true, "thinkingLevelMap": ["minimal": NSNull(), "xhigh": "extreme", "max": NSNull()]],
            ["provider": "other", "id": "plain", "reasoning": false]]
        let metadata: Object = ["type": "ymux_model_levels", "levels": ["moonshotai/kimi-k2.6": ["off", "low"]]]
        let text = "unrelated extension output\n" + jsonText(metadata) + "\n" + jsonText(["type": "response", "command": "get_available_models", "success": true, "data": ["models": models + [models[0]]]])
        let catalog = try PiCatalog.parse(text)
        XCTAssertEqual(catalog.map(\.model), ["google/gemini", "moonshotai/kimi-k2.6", "other/plain"])
        XCTAssertEqual(catalog[0].efforts, ["off", "low", "medium", "high", "xhigh"])
        XCTAssertEqual(catalog[1].efforts, ["off", "low"])
        XCTAssertEqual(catalog[2].efforts, ["off"])
        XCTAssertFalse(PiCatalog.discoveryExtension.contains("enabledModels"))
        XCTAssertFalse(PiCatalog.discoveryExtension.contains("scopedModels"))
        XCTAssertThrowsError(try PiCatalog.parse("{}"))
        XCTAssertThrowsError(try PiCatalog.parse(jsonText(["command": "get_available_models", "success": true, "data": ["models": models]])), "Thinking-level metadata must still come from the installed pi")
    }
    func testListModelsFallbackParsesOnlyTableRows() {
        let rows = PiCatalog.parseList("provider  model  context  max-out thinking images\nmoonshotai kimi-k2.6 262K 32K yes no\nnoise\nother plain 128K 8K no yes")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["provider"] as? String, "moonshotai")
        XCTAssertEqual(rows[0]["id"] as? String, "kimi-k2.6")
        XCTAssertEqual(rows[1]["reasoning"] as? Bool, false)
    }
    @MainActor func testPiStartsDisabledAndCatalogRefreshNeverEnablesIt() throws {
        let root = temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        let previous = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]])
            + ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low", "max"]]])
        let pi = capability("moonshotai/kimi", efforts: ["off", "low"])
        c.state.settings.modelCatalog = previous + [pi]
        XCTAssertNil(c.state.settings.allowedModels)
        XCTAssertEqual(c.availableModelChoices, previous.flatMap(\.choices), "An uncustomized allowlist keeps Codex/Claude on and Pi off")
        let curated = [previous[0].choices[1], previous[1].choices[0]]
        c.state.settings.modelCatalog = previous; c.state.settings.allowedModels = curated
        c.state.settings.modelCatalog = previous + [pi]
        XCTAssertEqual(c.state.settings.allowedModels, curated, "First discovery must not seed Pi into a curated allowlist")
        XCTAssertEqual(c.availableModelChoices, curated)
        c.state.settings.allowedModels = curated + [pi.choices[0]]
        c.state.settings.modelCatalog = previous + [pi, capability("google/later")]
        XCTAssertEqual(c.availableModelChoices, curated + [pi.choices[0]], "Explicit enable works; later discovery cannot add choices")
        c.state.settings.defaultModel = pi.choices[0]
        XCTAssertEqual(c.state.settings.modelsForRemoteHosts.defaultModel, pi.choices[0])
        XCTAssertEqual(ModelGroup.groups(pi.choices).map(\.title), ["moonshotai"])
        let oldRow: Object = ["provider": "pi", "model": "old/model", "name": "Old", "efforts": ["off"], "defaultEffort": "off", "isDefault": false, "enabledByDefault": true]
        c.state.settings.modelCatalog = previous + [try JSONDecoder().decode(ModelCapability.self, from: Data(jsonText(oldRow).utf8))]
        c.state.settings.allowedModels = nil
        XCTAssertFalse(c.availableModelChoices.contains { $0.provider == .pi }, "Cached v0.222.0 default-on flags are ignored")
    }
    func testMinimumVersion() throws {
        for version in ["1.5.2\n", "1.5.3", "1.6.0", "2.0.0"] { XCTAssertNoThrow(try PiCatalog.Version(version), version) }
        for version in ["1.5.1", "1.4.9", "0.84.4", "0.84.3", "not pi", "2.0"] {
            XCTAssertThrowsError(try PiCatalog.Version(version))
        }
    }
    @MainActor func testLaunchArgumentsAreTheSameForNewAndResumeAndRestrictReadOnly() throws {
        var s = session(); let ext = URL(fileURLWithPath: "/private/ext/ymux.ts")
        let first = try Coordinator.piArguments(executable: "/pi", session: s, extensionFile: ext)
        XCTAssertEqual(first, ["/pi", "--session-id", s.threadID, "--model", "moonshotai/kimi-k2.6", "--thinking", "off", "-e", ext.path])
        s.reportedTurnID = "prior"; s.readOnly = true
        let resumed = try Coordinator.piArguments(executable: "/pi", session: s, extensionFile: ext)
        XCTAssertEqual(resumed, first + ["--tools", "read,grep,find,ls"])
        XCTAssertFalse(resumed.contains("--no-extensions")); XCTAssertFalse(resumed.contains("--no-skills"))
    }
    @MainActor func testGeneratedExtensionUsesRoleToolsAbortAndNativeSignals() async throws {
        let root = temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let transport = try TerminalCLITransport(); try await transport.start()
        let s = session(); let folder = try transport.installPiExtension(session: s, directory: root)
        let text = try String(contentsOf: folder.appendingPathComponent("ymux.ts"))
        XCTAssertTrue(text.contains("ymux_read_inbox")); XCTAssertTrue(text.contains("ymux_send_message"))
        XCTAssertFalse(text.contains("\"name\":\"ymux_start_worker\""))
        for part in ["registerTool", "signal?.throwIfAborted()", "signal\n", "agent_settled", "model_select", "thinking_level_select", "ui_prompt_start", "ui_prompt_end", "source !== 'interactive'", "sendUserMessage", "ctx.abort()", "<ymux-application-context>"] { XCTAssertTrue(text.contains(part), part) }
        XCTAssertFalse(text.contains("wrapDialogs")); XCTAssertFalse(text.contains("ui.__ymux")); transport.stop()
    }
    @MainActor func testPiTransportEventsFollowNewAndRejectStaleBindings() async throws {
        let root = temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root); let s = session(); c.state.sessions = [s]
        c.claudePlugins[s.id] = root.appendingPathComponent("binding")
        do { _ = try await c.terminalCLIRequest(s.id, operation: "poll", body: ["binding": "stale"]); XCTFail() } catch {}
        _ = try await c.terminalCLIRequest(s.id, operation: "ready", body: ["binding": "binding", "threadId": s.threadID])
        _ = try await c.terminalCLIRequest(s.id, operation: "prompt", body: ["binding": "binding", "threadId": s.threadID, "text": "typed"])
        XCTAssertEqual(c.state.sessions[0].intent, "typed")
        _ = try await c.terminalCLIRequest(s.id, operation: "ready", body: ["binding": "binding", "threadId": "new-pi-session", "reason": "new"])
        XCTAssertEqual(c.state.sessions[0].threadID, "new-pi-session")
        XCTAssertEqual(c.state.sessions[0].previousThreadIDs, [s.threadID])
        XCTAssertTrue(c.claudeIsConnected(s.id))
        _ = try await c.terminalCLIRequest(s.id, operation: "event", body: ["binding": "binding", "threadId": "new-pi-session", "kind": "started", "turnId": "t"])
        _ = try await c.terminalCLIRequest(s.id, operation: "attention", body: ["binding": "binding", "tool": "bash", "title": "Approval needed", "dialogId": "d"])
        XCTAssertEqual(c.attention.first?.title, "Approval needed")
        XCTAssertEqual(c.attention.first?.params["tool"] as? String, "bash")
        XCTAssertEqual(c.attention.first?.method, "pi/requestApproval")
        _ = try await c.terminalCLIRequest(s.id, operation: "attention-resolved", body: ["binding": "binding", "tool": "bash", "dialogId": "d"])
        XCTAssertTrue(c.attention.isEmpty)
        _ = try await c.terminalCLIRequest(s.id, operation: "attention", body: ["binding": "binding", "tool": "Pi question", "title": "Input needed", "dialogId": "input"])
        XCTAssertEqual(c.attention.first?.title, "Input needed")
        XCTAssertEqual(c.attention.first?.method, "pi/requestInput")
        _ = try await c.terminalCLIRequest(s.id, operation: "attention-resolved", body: ["binding": "binding", "tool": "Pi question", "dialogId": "input"])
        _ = try await c.terminalCLIRequest(s.id, operation: "event", body: ["binding": "binding", "threadId": "new-pi-session", "kind": "completed", "turnId": "t", "reason": "error", "answer": "401 Unauthorized", "tokens": 1234])
        XCTAssertTrue(c.state.sessions[0].lastOutcome.hasPrefix("failed"))
        XCTAssertEqual(c.state.sessions[0].latestOutput, "401 Unauthorized")
        XCTAssertEqual(c.state.sessions[0].context?.tokens, 1234)
        _ = try await c.terminalCLIRequest(s.id, operation: "event", body: ["binding": "binding", "threadId": "new-pi-session", "kind": "started", "turnId": "abort-turn"])
        _ = try await c.terminalCLIRequest(s.id, operation: "event", body: ["binding": "binding", "threadId": "new-pi-session", "kind": "completed", "turnId": "abort-turn", "reason": "error", "aborted": true, "answer": "This operation was aborted"])
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "interrupted")
        XCTAssertEqual(c.state.sessions[0].lastOutcome, "interrupted", "pi can report an aborted request as an error; it is an interruption, not an authentication failure")
        _ = try await c.terminalCLIRequest(s.id, operation: "event", body: ["binding": "binding", "threadId": "new-pi-session", "kind": "completed", "turnId": "limited", "reason": "length", "answer": "Partial reply"])
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "failed")
        XCTAssertTrue(c.state.sessions[0].lastOutcome.contains("output token limit"))
        XCTAssertEqual(c.state.sessions[0].latestOutput, "Partial reply")
    }
    @MainActor func testPiToolNamespaceAndAppCommandAcknowledgement() async throws {
        let root = temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root); let s = session(); c.state.sessions = [s]
        c.claudePlugins[s.id] = root.appendingPathComponent("binding")
        c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date()
        c.state.toolResults["pi:\(s.threadID):call"] = jsonText(["success": true, "contentItems": [["text": "ok"]]])
        let r = try await c.terminalCLIRequest(s.id, operation: "result", body: ["binding": "binding", "id": "call"])
        XCTAssertEqual(object(r["result"])["success"] as? Bool, true)
        let delivery = Task { try await c.queuedTerminalDelivery(s.id, text: "steering", deliverAs: "steer", human: true) }
        for _ in 0..<100 where c.claudeCommands[s.id]?.isEmpty != false { try await Task.sleep(nanoseconds: 1_000_000) }
        let poll = try await c.terminalCLIRequest(s.id, operation: "poll", body: ["binding": "binding"])
        let command = object(poll["command"])
        XCTAssertEqual(string(command["deliverAs"]), "steer")
        _ = try await c.terminalCLIRequest(s.id, operation: "ack", body: ["binding": "binding", "id": string(command["id"]), "result": [:]])
        try await delivery.value
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
        XCTAssertEqual(c.state.sessions[0].intent, "steering")
    }
    @MainActor func testNativePiModelAndThinkingFollowUserEvenOutsideAllowlist() async throws {
        let root = temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root); let s = session(); c.state.sessions = [s]
        c.claudePlugins[s.id] = root.appendingPathComponent("binding")
        c.state.settings.modelCatalog = [capability(s.modelChoice!.model)]
        c.state.settings.allowedModels = [s.modelChoice!]
        let chosen = ModelChoice(provider: .pi, model: "other/private-model", effort: "high")
        _ = try await c.terminalCLIRequest(s.id, operation: "pi-configuration", body: ["binding": "binding", "threadId": s.threadID, "model": chosen.model, "effort": chosen.effort])
        XCTAssertEqual(c.state.sessions[0].modelChoice, chosen)
        XCTAssertGreaterThan(c.state.sessions[0].revision, s.revision)
        XCTAssertFalse(c.availableModelChoices.contains(chosen)); XCTAssertEqual(c.state.settings.allowedModels, [s.modelChoice!])
        _ = try await c.terminalCLIRequest(s.id, operation: "poll", body: ["binding": "binding", "threadId": s.threadID, "model": chosen.model, "effort": "xhigh"])
        let current = c.state.sessions[0]
        XCTAssertEqual(current.modelChoice?.effort, "xhigh", "The heartbeat repairs a missed thinking event")
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(current))
        let args = try Coordinator.piArguments(executable: "/pi", session: decoded, extensionFile: root.appendingPathComponent("ymux.ts"))
        XCTAssertEqual(args[args.firstIndex(of: "--model")! + 1], chosen.model)
        XCTAssertEqual(args[args.firstIndex(of: "--thinking")! + 1], "xhigh")
        _ = try await c.terminalCLIRequest(s.id, operation: "pi-configuration", body: ["binding": "binding", "threadId": "previous", "model": "old/model", "effort": "off"])
        XCTAssertEqual(c.state.sessions[0].modelChoice, decoded.modelChoice)
        do { try await c.changeModel(s.id, to: chosen); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("enabled model"), error.localizedDescription) }
    }
    @MainActor func testPiSupportDependsOnItsOwnCLIOnEveryHost() async throws {
        let root = temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root); let s = session(); c.state.sessions = [s]
        c.state.settings.modelCatalog = [capability(s.modelChoice!.model, efforts: ["off"])]
        c.state.settings.allowedModels = [s.modelChoice!]; c.state.settings.piExecutable = "/bin/echo"
        XCTAssertTrue(c.canStartWork(provider: .pi)); XCTAssertNil(c.providerProblem(.pi))
        try await c.changeModel(s.id, to: s.modelChoice!)
        XCTAssertNil(c.state.sessions[0].activeTurn)
        c.state.settings.piExecutable = "/nonexistent/pi"
        XCTAssertFalse(c.canStartWork(provider: .pi)); XCTAssertTrue(c.providerProblem(.pi)?.contains("Pi isn't installed") == true)
        XCTAssertTrue(AgentProvider.pi.terminalHosted); XCTAssertFalse(AgentProvider.codex.terminalHosted)
        XCTAssertTrue(QuitPlan(working: [.pi], open: [.pi], codexConnected: false).interrupt)
    }
    #if os(macOS)
    @MainActor func testConcurrentPrepareKeepsTheFirstPiBinding() async throws {
        let root = temporary(); try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("pi")
        try "#!/bin/sh\nsleep 0.05\nprintf '1.5.2\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let c = try Coordinator(directory: root.appendingPathComponent("data"));         c.state.settings.piExecutable = executable.path
        let s = session(); c.state.sessions = [s]
        async let first: Void = c.prepareTerminalCLI(s)
        async let second: Void = c.prepareTerminalCLI(s)
        _ = try await (first, second)
        let folders = try FileManager.default.contentsOfDirectory(at: c.directory.appendingPathComponent("pi/" + s.id), includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 1, "Version lookup must not let a second prepare invalidate the already launched extension")
        XCTAssertEqual(c.claudePlugins[s.id]?.lastPathComponent, folders.first?.lastPathComponent)
        c.claudePlugins[s.id] = nil
        try "#!/bin/sh\nprintf '1.5.1\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
        do { try await c.prepareTerminalCLI(s); XCTFail("An old pi version was prepared for launch") }
        catch { XCTAssertTrue(error.localizedDescription.contains("1.5.2")) }
        XCTAssertNil(c.claudePlugins[s.id], "The old CLI must be refused before installing its extension")
        c.claudeTransport?.stop()
    }
    #endif
    private func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("pi-tests-" + UUID().uuidString) }
    private func capability(_ id: String, efforts: [String] = ["off"]) -> ModelCapability { ModelCapability(provider: .pi, model: id, name: id, efforts: efforts, defaultEffort: efforts[0], isDefault: false) }
    private func session() -> Session {
        var s = Session(projectID: "/p", title: "Pi worker", workspace: "/p")
        s.threadID = UUID().uuidString.lowercased(); s.modelChoice = ModelChoice(provider: .pi, model: "moonshotai/kimi-k2.6", effort: "off")
        return s
    }
}
