import XCTest
import YmuxProtocol
@testable import YmuxCore

final class PiLeadTests: XCTestCase {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("pi-leads-" + UUID().uuidString) }
    private func choice(_ effort: String = "off") -> ModelChoice { ModelChoice(provider: .pi, model: "moonshotai/kimi-k2.6", effort: effort) }
    private func session(manager: Bool = false) -> Session {
        var s = Session(projectID: "/p", title: "Pi", workspace: "/p", manager: manager)
        s.modelChoice = choice(); s.threadID = "pi-thread"; return s
    }
    @MainActor private func bind(_ c: Coordinator, _ s: Session) {
        c.state.sessions = [s]; c.claudePlugins[s.id] = c.directory.appendingPathComponent("binding")
        c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date()
    }
    @MainActor private func request(_ c: Coordinator, _ s: Session, _ op: String, _ fields: Object = [:]) async throws -> Object {
        var body = fields; body["binding"] = c.claudePlugins[s.id]?.lastPathComponent ?? "binding"
        if body["threadId"] == nil { body["threadId"] = c.state.sessions.first { $0.id == s.id }?.threadID ?? s.threadID }
        return try await c.terminalCLIRequest(s.id, operation: op, body: body)
    }
    @MainActor private func command(_ c: Coordinator, _ s: Session) async throws -> Object {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            let poll = try await request(c, s, "poll")
            if let command = poll["command"] as? Object { return command }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw YmuxError.message("Test did not receive a terminal command")
    }
    @MainActor private func ack(_ c: Coordinator, _ s: Session, _ cmd: Object, _ result: Object = [:], error: String? = nil) async throws {
        var fields: Object = ["id": string(cmd["id"]), "result": result]; if let error { fields["error"] = error }
        _ = try await request(c, s, "ack", fields)
    }
    private func entries(system: Bool) -> [Object] {
        var rows: [Object] = [
            ["type": "message", "id": "u", "message": ["role": "user", "content": [["type": "text", "text": "Keep the task"], ["type": "image", "mimeType": "image/png", "data": "visible-image"]]]],
            ["type": "message", "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "HIDDEN-REASONING"], ["type": "text", "text": "Visible answer", "textSignature": "HIDDEN-SIGNATURE"], ["type": "toolCall", "id": "call", "name": "read", "arguments": ["path": "/file"]]]]],
            ["type": "message", "message": ["role": "toolResult", "toolCallId": "call", "toolName": "read", "content": [["type": "text", "text": "visible tool output"]], "details": ["private": "HIDDEN-DETAILS"]]],
            ["type": "custom", "data": ["secret": "HIDDEN-PRIVATE"]],
            ["type": "custom_message", "display": false, "content": "HIDDEN-CUSTOM"],
            ["type": "custom_message", "display": true, "customType": "notice", "content": "Visible notice"],
            ["type": "message", "message": ["role": "bashExecution", "command": "pwd", "output": "/project", "exitCode": 0]]]
        if system { rows.insert(["type": "message", "message": ["role": "system", "content": "HIDDEN-SYSTEM"]], at: 0) }
        return rows
    }
    func testCheckpointReadsBothPiFormatsWithoutSystemReasoningOrPrivateState() throws {
        for system in [false, true] {
            let value = try PiCheckpoint.conversation(["threadId": "t", "entries": entries(system: system)])
            XCTAssertEqual((value["messages"] as? [Object])?.count, 5)
            let text = jsonText(value)
            for visible in ["Keep the task", "visible-image", "Visible answer", "visible tool output", "Visible notice", "/project", "toolCallId"] { XCTAssertTrue(text.contains(visible), visible) }
            XCTAssertFalse(text.contains("HIDDEN"))
        }
        XCTAssertThrowsError(try PiCheckpoint.conversation(["threadId": "", "entries": []]))
    }
    @MainActor func testPiCheckpointTransportPublishesOnlyVisibleMessages() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let c = try Coordinator(directory: r), s = session(); bind(c, s)
        let start = try await request(c, s, "checkpoint-start")
        let text = jsonText(["threadId": s.threadID, "entries": entries(system: true)])
        _ = try await request(c, s, "checkpoint-chunk", ["uploadId": string(start["uploadId"]), "index": 0, "text": text])
        let end = try await request(c, s, "checkpoint-finish", ["uploadId": string(start["uploadId"]), "count": 1])
        let file = r.appendingPathComponent("pi/\(s.id)/transcript.json")
        XCTAssertEqual(string(end["path"]), file.path)
        let saved = try String(contentsOf: file); XCTAssertFalse(saved.contains("HIDDEN")); XCTAssertTrue(saved.contains("Visible answer"))
    }
    @MainActor func testRoleCatalogChangesAndPiHasNoClaudeBackgroundReports() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let c = try Coordinator(directory: r); var s = session(manager: true); bind(c, s)
        let first = try await request(c, s, "ready")
        let top = first["tools"] as? [Object] ?? []
        XCTAssertTrue(top.contains { string($0["name"]) == "ymux_start_worker" })
        XCTAssertFalse(c.claudeContext(s).contains("background command you have nothing"))
        XCTAssertTrue(c.claudeContext(s).contains("Pi has no native background-task reporting"))
        s.coordinatorGoalID = "goal"; c.state.sessions = [s]
        let lead = try await request(c, s, "poll", ["toolRevision": string(first["toolRevision"])])
        let tools = lead["tools"] as? [Object] ?? []
        XCTAssertNotEqual(string(lead["toolRevision"]), string(first["toolRevision"]))
        XCTAssertTrue(tools.contains { string($0["name"]) == "ymux_update_goal" })
        XCTAssertTrue(tools.allSatisfy { !Coordinator.scheduledGoalToolNames.contains(string($0["name"])) && !Coordinator.remoteHostToolNames.contains(string($0["name"])) })
        let unchanged = try await request(c, s, "poll", ["toolRevision": string(lead["toolRevision"])])
        XCTAssertNil(unchanged["tools"])
        s.manager = false; s.coordinatorGoalID = nil; s.standalone = true; s.quickChat = true; c.state.sessions = [s]
        let quick = try await request(c, s, "poll")
        XCTAssertEqual((quick["tools"] as? [Object])?.map { string($0["name"]) }, [Coordinator.quickChatHandoffTool, Coordinator.guideToolName])
        s.quickChat = nil; s.sideChatGoalID = "goal"; c.state.sessions = [s]
        XCTAssertEqual(Set(Coordinator.dynamicTools(for: s).map { string($0["name"]) }), Coordinator.sideChatToolNames)
        do { _ = try await request(c, s, "background", ["tasks": ["invented"]]); XCTFail() } catch {}
        XCTAssertFalse(c.hasBackgroundWork(s))
    }
    @MainActor func testPiNewClearsManagerAndQuickDiscussionOnceAndKeepsRoleAndChoice() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        for quick in [false, true] {
            let c = try Coordinator(directory: r.appendingPathComponent(quick ? "quick" : "manager"))
            c.state.settings.piExecutable = "/bin/echo"
            var s = session(manager: !quick); if quick { s.standalone = true; s.quickChat = true }; bind(c, s)
            _ = c.recordDiscussionUserMessage(s.id, text: "Earlier discussion")
            let service = HostService(model: c, hostName: "Fixture", ymuxVersion: "test")
            let clear = Task { if quick { try await c.clearQuickChat() } else { _ = try await service.clearManager(HostAPI.ManagerClear(requestID: UUID().uuidString)) } }
            let cmd = try await command(c, s)
            XCTAssertEqual(string(cmd["operation"]), "clear"); XCTAssertEqual(string(cmd["threadId"]), s.threadID)
            _ = try await request(c, s, "ready", ["threadId": "after-new", "reason": "new"])
            try await ack(c, s, cmd, ["cleared": true]); try await clear.value
            XCTAssertEqual(c.state.sessions[0].modelChoice, s.modelChoice)
            XCTAssertEqual(c.state.sessions[0].previousThreadIDs, [s.threadID])
            XCTAssertEqual(c.state.sessions[0].manager, s.manager)
            XCTAssertTrue(quick ? c.quickChatDiscussion.isEmpty : c.managerDiscussion.isEmpty)
            let count = quick ? c.view.quickChatDiscussionClears : c.view.managerDiscussionClears
            _ = try await request(c, s, "ready", ["threadId": "after-new", "reason": "new"])
            XCTAssertEqual(quick ? c.view.quickChatDiscussionClears : c.view.managerDiscussionClears, count)
        }
    }
    @MainActor func testPiProviderSurvivesWorkspaceWireAndRemoteHostMapping() throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let c = try Coordinator(directory: r); let s = session(); c.state.sessions = [s]
        let service = HostService(model: c, hostName: "Fixture", ymuxVersion: "test")
        let workspace = service.workspaceFeed.workspace()
        let data = try HostJSON.encoder().encode(workspace)
        let decoded = try HostJSON.decoder().decode(HostAPI.Workspace.self, from: data)
        XCTAssertEqual(decoded.sessions.first?.model?.provider, "pi")
        let view = HostWorkspaceMapping.view(decoded, discussions: [:], settings: Settings(), connected: true, offline: nil)
        XCTAssertEqual(view.state.sessions.first?.provider, .pi)
        var value = try JSONSerialization.jsonObject(with: data) as! Object
        var sessions = value["sessions"] as! [Object]
        var model = sessions[0]["model"] as! Object; model["provider"] = "future-harness"; sessions[0]["model"] = model; value["sessions"] = sessions
        let future = try HostJSON.decoder().decode(HostAPI.Workspace.self, from: JSONSerialization.data(withJSONObject: value))
        XCTAssertEqual(future.sessions.count, decoded.sessions.count)
        XCTAssertEqual(future.sessions.first?.model?.provider, "future-harness", "Provider DTOs are strings, so one unfamiliar provider cannot break the workspace")
    }
    @MainActor func testPiHistoryIsRecognizedAfterSwitchingToAnotherHarness() throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let c = try Coordinator(directory: r); var s = session()
        s.modelChoice = ModelChoice(provider: .codex, model: "gpt-6-luna", effort: "high")
        s.conversationHistory = [ConversationBinding(provider: .pi, threadID: "prior-pi", transcriptPath: "/prior.json", time: Date())]
        XCTAssertTrue(s.hasPiHistory)
        XCTAssertFalse(c.moveBlockers([], [s]).contains { $0.contains("pi session history") })
        s.conversationHistory = nil
        XCTAssertFalse(s.hasPiHistory)
        XCTAssertFalse(c.moveBlockers([], [s]).contains { $0.contains("pi session history") })
    }
    @MainActor func testModelChangeReceiptDoesNotInventConversationInput() throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let c = try Coordinator(directory: r); var s = session(); s.standalone = true
        XCTAssertTrue(c.shouldStartBlankTerminal(s))
        c.state.receipts = [ActionReceipt(sessionID: s.id, operation: "session/model/change", detail: "choice")]
        XCTAssertTrue(c.shouldStartBlankTerminal(s))
        c.state.receipts.append(ActionReceipt(sessionID: s.id, operation: "turn/start", detail: "input"))
        XCTAssertFalse(c.shouldStartBlankTerminal(s))
    }
    #if os(macOS)
    @MainActor private func local(_ r: URL) throws -> (Coordinator, Project) {
        let c = try Coordinator(directory: r);         c.state.settings.piExecutable = "/bin/echo"; c.state.settings.claudeExecutable = "/bin/echo"
        c.state.settings.projectRoot = r.appendingPathComponent("projects").path
        try FileManager.default.createDirectory(atPath: c.state.settings.projectRoot, withIntermediateDirectories: true)
        let p = try c.createProject(name: "Fixture", goal: "Test Pi leads")
        c.state.settings.modelCatalog = [ModelCapability(provider: .pi, model: choice().model, name: "Kimi", efforts: ["off", "low"], defaultEffort: "off", isDefault: false)]
        c.state.settings.allowedModels = [choice(), choice("low")]; c.state.settings.defaultModel = choice()
        return (c, p)
    }
    @MainActor func testPiCanCreateManagerQuickChatSideChatScheduledAndDelegatedLeads() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r)
        let manager = try await c.createSession(projectID: p.id, title: "Manager", workspace: p.path, manager: true, modelChoice: choice())
        XCTAssertEqual(c.topManager?.id, manager)
        c.state.settings.quickChatProjectID = p.id; c.state.settings.quickChatModel = choice()
        let quick = try await c.quickChatSession(); XCTAssertEqual(c.state.sessions.first { $0.id == quick }?.provider, .pi)
        let goal = try c.createGoal(title: "Human first", detail: "", projectIDs: [p.id], workState: .human, humanAction: "Review", modelChoice: choice())
        XCTAssertEqual(goal.ownerModelChoice, choice())
        let side = try await c.sideChatSession(goal.id); XCTAssertEqual(c.state.sessions.first { $0.id == side }?.provider, .pi)
        c.busy = true // These intent-only tests must not dispatch real model work.
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: Date().addingTimeInterval(600))); item.title = "Scheduled"; item.modelChoice = choice()
        XCTAssertNoThrow(try c.saveScheduledGoal(item, expectedRevision: nil))
        let delegated = try c.updateGoal(managerID: manager, args: ["title": "Delegated", "provider": "pi", "model": choice().model, "effort": "off"], automaticOwner: true)
        XCTAssertEqual(delegated.ownerModelChoice, choice())
        for task in c.goalWorkTasks.values { task.cancel() }
    }
    @MainActor func testPhoneCanReplyMessageAndCreatePiGoals() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r); let s = session(manager: true); bind(c, s)
        let service = HostService(model: c, hostName: "Fixture", ymuxVersion: "test")
        let send = Task { try await service.messageManager(HostAPI.ManagerMessage(text: "Phone message", requestID: UUID().uuidString)) }
        let cmd = try await command(c, s)
        XCTAssertEqual(string(cmd["operation"]), "prompt")
        try await ack(c, s, cmd, ["turn": ["id": "phone-turn"]])
        let result = try await send.value; XCTAssertEqual(result.outcome, "sent")
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        c.busy = true
        let goal = try c.createGoal(title: "Existing Pi", detail: "", projectIDs: [p.id], workState: .human, humanAction: "Reply", modelChoice: choice())
        let reply = try service.reply(HostAPI.Reply(goalID: goal.id, text: "Phone reply", requestID: UUID().uuidString))
        XCTAssertEqual(reply.outcome, "sent"); XCTAssertTrue(c.goalLedger(goal.id).contains { $0.body == "Phone reply" })
        XCTAssertEqual(try service.create(HostAPI.NewGoal(title: "Pi chosen", model: choice().id, requestID: UUID().uuidString)).outcome, "created")
        XCTAssertEqual(try service.create(HostAPI.NewGoal(title: "Pi default", requestID: UUID().uuidString)).outcome, "created")
        XCTAssertTrue(service.workspaceFeed.workspace().models.contains { $0.provider == "pi" })
        for task in c.goalWorkTasks.values { task.cancel() }
    }
    @MainActor func testIdlePiSwitchKeepsThreadAndPersistsBeforeCallingExtensionWithoutDoubleRevision() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r); var s = session(); s.projectID = p.id; s.workspace = p.path; bind(c, s)
        let change = Task { try await c.changeModel(s.id, to: choice("low")) }
        let cmd = try await command(c, s)
        XCTAssertEqual(string(cmd["operation"]), "change-model", "Idle changes must not send interrupt")
        let saved = try StoreReadback.snapshot(r.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.sessions[0].modelChoice, choice("low")); XCTAssertEqual(saved.receipts.last?.state, "Requested")
        _ = try await request(c, s, "pi-configuration", ["model": choice().model, "effort": "off"])
        try await ack(c, s, cmd, ["threadId": s.threadID, "model": choice().model, "effort": "low"])
        try await change.value
        XCTAssertEqual(c.state.sessions[0].threadID, s.threadID)
        XCTAssertEqual(c.state.sessions[0].modelChoice, choice("low")); XCTAssertEqual(c.state.sessions[0].revision, s.revision + 1)
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted"); XCTAssertFalse(c.shouldStartBlankTerminal(s))
    }
    @MainActor func testNativeNewDuringModelChangeIsNeverRolledBackToOldThread() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, _) = try local(r); let s = session(); bind(c, s)
        let change = Task { try await c.changeModel(s.id, to: choice("low")) }
        let cmd = try await command(c, s)
        _ = try await request(c, s, "ready", ["threadId": "user-new", "reason": "new"])
        try await ack(c, s, cmd, ["threadId": s.threadID, "model": choice().model, "effort": "low"])
        do { try await change.value; XCTFail() } catch {}
        XCTAssertEqual(c.state.sessions[0].threadID, "user-new")
        XCTAssertEqual(c.state.sessions[0].previousThreadIDs, [s.threadID])
    }
    @MainActor func testRefusedPiSwitchKeepsOldBindingAndCancelledUnknownCommandIsNeverReplayed() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, _) = try local(r); let s = session(); bind(c, s)
        let refused = Task { try await c.changeModel(s.id, to: choice("low")) }
        let first = try await command(c, s)
        try await ack(c, s, first, error: "Pi model is unavailable or has no credentials")
        do { try await refused.value; XCTFail() } catch {}
        XCTAssertEqual(c.state.sessions[0].modelChoice, s.modelChoice); XCTAssertEqual(c.state.sessions[0].threadID, s.threadID)
        XCTAssertEqual(c.state.receipts.last?.state, "Not delivered")
        let unknown = Task { try await c.changeModel(s.id, to: choice("low")) }
        _ = try await command(c, s); unknown.cancel()
        do { try await unknown.value; XCTFail() } catch {}
        XCTAssertEqual(c.state.receipts.last?.state, "Outcome unknown")
        XCTAssertEqual(c.state.sessions[0].activity, "Unknown"); XCTAssertTrue(c.claudeCommands[s.id]?.isEmpty != false)
        _ = try await request(c, s, "poll", ["model": choice().model, "effort": "low", "idle": true])
        XCTAssertEqual(c.state.sessions[0].modelChoice, choice("low")); XCTAssertEqual(c.state.sessions[0].activity, "Idle")
    }
    #endif
}
