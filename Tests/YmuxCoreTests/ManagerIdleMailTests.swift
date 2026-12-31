import XCTest
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
@testable import YmuxCore

/// #393: messages to the goal manager (the user's front conversation) waited until the user
/// next talked to it. Once it's idle and nobody is typing to it, ymux starts one turn for them,
/// as idle mail does for every other agent.
final class ManagerIdleMailTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, manager: Session, lead: Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-393-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: root.path, manager: true)
        manager.threadID = "manager"; manager.activity = "Idle"
        var lead = Session(projectID: "meta", title: "Goal · Wispr Flow alternative", workspace: root.path, manager: true)
        lead.threadID = "lead"; lead.parentID = manager.id
        var goal = Goal(managerID: lead.id, title: "Wispr Flow alternative")
        goal.automaticOwner = true; lead.coordinatorGoalID = goal.id
        c.state.sessions = [manager, lead]; c.state.goals = [goal]
        return (c, root, manager, lead)
    }
    private var later: Date { Date().addingTimeInterval(Coordinator.idleMailGrace + 1) }
    @MainActor private func index(_ c: Coordinator, _ id: String) -> Int { c.state.sessions.firstIndex { $0.id == id }! }
    @MainActor private func idle(_ c: Coordinator, _ id: String) {
        let i = index(c, id); c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle"
    }
    @MainActor private func turns(_ c: Coordinator, _ id: String) -> [ActionReceipt] {
        c.state.receipts.filter { $0.sessionID == id && $0.operation == "turn/start" }
    }

    @MainActor func testCloseDeliversReadButUnacknowledgedMailToTheSuccessor() async throws {
        let (c, root, first, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        c.recordDiscussionUserMessage(first.id, text: "Welcome")
        let second = try c.newManagerConversation()
        let i = index(c, second)
        c.state.sessions[i].threadID = "second"; idle(c, second)
        c.recordDiscussionUserMessage(second, text: "Other")
        _ = try c.sendMessage(from: lead.id, to: second, text: "Still waiting")
        c.state.supervisorUpdates?[0].delivery = "delivered"
        c.state.supervisorUpdates?[0].readAt = Date()
        c.state.supervisorUpdates?[0].uncertainSends = Coordinator.uncertainSendLimit
        try await c.closeManagerConversation(second)
        let moved = try XCTUnwrap(c.view.managerInboxMessages.first)
        XCTAssertEqual(moved.delivery, "pending"); XCTAssertNil(moved.readAt)
        XCTAssertNil(moved.uncertainSends)
        await c.deliverIdleMail(now: later)
        XCTAssertEqual(turns(c, first.id).count, 1)
        XCTAssertTrue(turns(c, first.id).first?.detail.contains("Still waiting") == true)
        XCTAssertEqual(c.view.managerInboxMessages.first?.delivery, "delivered")
    }

    @MainActor func testAnIdleGoalManagerGetsOneTurnForNewMessagesAndNotAgainForThem() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")

        let sent = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Please open a project for the dictation app")
        XCTAssertEqual(string(sent["status"]), "queued")
        let note = string(sent["note"])
        XCTAssertFalse(note.contains("No turn is started"), note)
        XCTAssertTrue(note.contains("starts a turn"), note)
        XCTAssertTrue(turns(c, manager.id).isEmpty, "Nothing is started before the grace period")
        await c.deliverIdleMail()
        XCTAssertTrue(turns(c, manager.id).isEmpty, "The grace period lets a sender go first")

        await c.deliverIdleMail(now: later)
        XCTAssertEqual(turns(c, manager.id).count, 1)
        let intent = c.state.sessions[index(c, manager.id)].intent
        XCTAssertTrue(intent.contains("Please open a project for the dictation app") && intent.contains(string(sent["message_id"])), intent)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "delivered")
        // Its answer reads as a delivery in the goal manager's discussion, as other leads' deliveries do.
        XCTAssertEqual(c.state.managerDiscussion?.turnTrigger, "A message from Goal · Wispr Flow alternative")
        c.recordDiscussionReply(manager.id, turn: ["id": "t1", "items": [["type": "agentMessage", "text": "The lead asks for a new project."]]])
        let entry = try XCTUnwrap(c.managerDiscussion.last)
        XCTAssertEqual(entry.kind, "update"); XCTAssertEqual(entry.quotedAction, "A message from Goal · Wispr Flow alternative")

        // Delivered but not acknowledged: no second turn for the same message.
        idle(c, manager.id)
        await c.deliverIdleMail(now: later.addingTimeInterval(120))
        XCTAssertEqual(turns(c, manager.id).count, 1)
        XCTAssertEqual(c.view.managerInboxCount, 1, "It still waits for acknowledgement")

        // A new message starts a new turn carrying only itself.
        let second = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Second request")
        await c.deliverIdleMail(now: later.addingTimeInterval(240))
        XCTAssertEqual(turns(c, manager.id).count, 2)
        let next = c.state.sessions[index(c, manager.id)].intent
        XCTAssertTrue(next.contains("Second request") && next.contains(string(second["message_id"])))
        XCTAssertTrue(next.contains("Nothing new."))
        _ = c.inboxResult(manager.id)
        try c.acknowledgeInbox(manager.id, ids: [string(sent["message_id"]), string(second["message_id"])])
        c.markManagerDiscussionSeen()
        c.recordDiscussionReply(manager.id, turn: ["id": "t2", "items": [["type": "agentMessage", "text": "Nothing new."]]])
        XCTAssertEqual(c.view.managerInboxCount, 0)
        XCTAssertEqual(c.managerDiscussion.last?.kind, "status")
        XCTAssertFalse(c.view.managerDiscussionUnseen)
        XCTAssertFalse(next.contains("Please open a project"), "Each message is carried once")
    }

    @MainActor func testARunningGoalManagerIsntInterruptedAndGetsItsMailAfterTheTurn() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        let i = index(c, manager.id)
        c.state.sessions[i].activeTurn = "user-turn"; c.state.sessions[i].activity = "Running"
        let sent = try await c.deliverMessage(from: lead.id, to: manager.id, text: "While you were busy")
        XCTAssertEqual(string(sent["status"]), "queued")
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty, "No steer, no interrupt, no new turn")
        XCTAssertTrue(c.idleMailHold(manager.id)?.contains("running") == true)
        idle(c, manager.id)
        await c.deliverIdleMail(now: later)
        XCTAssertEqual(turns(c, manager.id).count, 1)
    }

    /// The user's turn reminded it; it read the messages but forgot to acknowledge them.
    @MainActor func testMessagesItReadInAnyTurnDontStartAnother() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        let i = index(c, manager.id)
        c.state.sessions[i].activeTurn = "user-turn"; c.state.sessions[i].activity = "Running"
        let sent = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Read me")
        let read = await c.executeTool(id: 1, params: ["threadId": manager.threadID, "callId": "read-1", "tool": "ymux_read_inbox", "arguments": [:]])
        XCTAssertEqual(read["success"] as? Bool, true)
        let read1 = try XCTUnwrap(c.state.supervisorUpdates?.first { $0.id == string(sent["message_id"]) })
        XCTAssertNotNil(read1.readAt); XCTAssertEqual(read1.delivery, "pending", "What a read shows doesn't change")
        let saved = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertNotNil(saved.supervisorUpdates?.first { $0.id == read1.id }?.readAt, "It's saved")
        idle(c, manager.id)
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertEqual(c.view.managerInboxCount, 1, "Reading isn't acknowledgement")
        // Other agents keep their rule: reading leaves the message pending.
        let other = try c.sendMessage(from: manager.id, to: lead.id, text: "For the lead")
        _ = await c.executeTool(id: 2, params: ["threadId": lead.threadID, "callId": "read-2", "tool": "ymux_read_inbox", "arguments": [:]])
        XCTAssertNil(c.state.supervisorUpdates?.first { $0.id == string(other["message_id"]) }?.readAt)
    }

    @MainActor func testNoTurnWhileTheUserIsTypingToItOrAQuestionWaits() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Waiting for you")
        func held(_ label: String, _ words: String) async {
            await c.deliverIdleMail(now: later)
            XCTAssertTrue(c.state.receipts.isEmpty, label)
            let hold = c.idleMailHold(manager.id) ?? ""
            XCTAssertTrue(hold.contains(words), label + ": " + hold)
        }
        // Text in the goal manager page's reply box.
        var draft = true
        c.managerComposerHasDraft = { _ in draft }
        await held("draft", "reply box")
        draft = false
        // The user typed in its terminal a moment ago.
        c.noteTerminalInput(manager.id, .text)
        await held("typing", "typed")
        // Long enough ago, but a Codex prompt box can't be read: anything typed since its last turn holds it.
        c.terminalInputs[manager.id] = Date().addingTimeInterval(-600)
        c.turnStartedAt[manager.id] = Date().addingTimeInterval(-900)
        await held("unsent prompt", "typed")
        c.turnStartedAt[manager.id] = Date().addingTimeInterval(-300)
        // The user sent it something a moment ago.
        c.humanMessageAt[manager.id] = Date()
        await held("just talked", "talked to it")
        c.humanMessageAt[manager.id] = Date().addingTimeInterval(-600)
        // A question or approval waits for the user in its terminal.
        c.attention = [Attention(id: "q", wireID: 1, method: "approval", params: [:], sessionID: manager.id, generation: 0)]
        await held("question", "approval")
        c.attention = []
        XCTAssertNil(c.idleMailHold(manager.id))
        await c.deliverIdleMail(now: later)
        XCTAssertEqual(turns(c, manager.id).count, 1)
    }

    @MainActor func testRetiredMessagesAndOtherSessionsDontCount() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "From a goal that closes")
        c.state.goals?[0].status = "done"
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty, "A retired message starts nothing")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending")
    }

    /// A goal manager that isn't running isn't started for its mail, and none is created.
    @MainActor func testAGoalManagerThatIsntRunningIsntStarted() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        c.state.settings.claudeExecutable = "/usr/bin/true"
        let i = index(c, manager.id)
        c.state.sessions[i].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Hello")
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertFalse(c.claudeReady.contains(manager.id))
        XCTAssertTrue(c.idleMailHold(manager.id)?.contains("isn't running") == true, c.idleMailHold(manager.id) ?? "")
        XCTAssertEqual(c.state.sessions.count, 2)
    }

    @MainActor func testClaudeSteeringArrivesWithNextToolResultAndDoesNotConsumeAgentMail() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["commands"])
        c.state.sessions[0].activeTurn = "running"; c.state.sessions[0].activity = "Running"
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Agent mail")
        let result = try await c.messageGoalManager("Also compare trains")
        XCTAssertEqual(result, "steered")
        XCTAssertEqual(c.managerDiscussion.last?.body, "Also compare trains")
        XCTAssertEqual(c.topManager?.activeTurn, "running")
        XCTAssertTrue(c.claudeCommands[manager.id]?.isEmpty != false)
        let query: Object = ["threadId": manager.threadID, "turnId": "running", "binding": "binding"]
        let step = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: query)
        XCTAssertTrue(string(step["text"]).contains("Also compare trains"))
        XCTAssertFalse(string(step["text"]).contains("Agent mail"))
        XCTAssertEqual(c.view.managerInboxCount, 1)
        let offer = try XCTUnwrap(step["inputID"] as? String)
        XCTAssertEqual(c.topManager?.pendingClaudeInput, ["Also compare trains"])
        let repeatStep = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: query)
        XCTAssertEqual(repeatStep["inputID"] as? String, offer)
        try await c.messageGoalManager("Then hotels")
        var receipt = query
        receipt["inputAck"] = offer
        let next = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: receipt)
        XCTAssertEqual(c.topManager?.pendingClaudeInput, ["Then hotels"])
        XCTAssertFalse(string(next["text"]).contains("trains"))
        let nextID = try XCTUnwrap(next["inputID"] as? String)
        XCTAssertNotEqual(nextID, offer)
        let stale = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: receipt)
        XCTAssertEqual(stale["inputID"] as? String, nextID)
        receipt["inputAck"] = nextID
        let again = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: receipt)
        XCTAssertNil(again["text"]); XCTAssertNil(c.topManager?.pendingClaudeInput)
        XCTAssertTrue(turns(c, manager.id).isEmpty)
    }

    @MainActor func testYmuxToolResultCarriesOnlyMainTurnInputAndCompletionConfirmsIt() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["commands"])
        c.state.sessions[0].activeTurn = "turn"; c.state.sessions[0].activity = "Running"
        _ = try c.sendMessage(from: lead.id, to: manager.id, text: "Agent mail")
        try await c.messageGoalManager("Use the train")
        let key = "claude:\(manager.threadID):tool"
        c.state.toolResults[key] = jsonText(["success": true, "contentItems": [["type": "inputText", "text": "goals"]]] as Object)
        var request: Object = ["id": "tool", "binding": "binding", "threadId": manager.threadID]
        let child = try await c.claudeRequest(manager.id, operation: "result", body: request)
        XCTAssertNil(child["text"]); XCTAssertNotNil(child["result"])
        request["turnId"] = "earlier"
        let stale = try await c.claudeRequest(manager.id, operation: "result", body: request)
        XCTAssertNil(stale["text"])
        request["turnId"] = "turn"
        let result = try await c.claudeRequest(manager.id, operation: "result", body: request)
        XCTAssertTrue(string(result["text"]).contains("Use the train"))
        XCTAssertFalse(string(result["text"]).contains("Agent mail"))
        XCTAssertEqual(c.view.managerInboxMessages.first?.delivery, "pending")
        XCTAssertFalse(c.state.toolResults[key]?.contains("Use the train") == true)
        request["kind"] = "completed"; request["inputAck"] = try XCTUnwrap(result["inputID"])
        _ = try await c.claudeRequest(manager.id, operation: "event", body: request)
        await c.deliverClaudeInput(manager.id)
        XCTAssertNil(c.topManager?.pendingClaudeInput)
        XCTAssertTrue(turns(c, manager.id).isEmpty)
    }

    @MainActor func testSavedCompletionConfirmsAnOfferAfterReconnect() async throws {
        let (c, root, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["commands"])
        c.state.sessions[0].activeTurn = "turn"; c.state.sessions[0].activity = "Running"
        try await c.messageGoalManager("Already seen")
        var body: Object = ["threadId": manager.threadID, "turnId": "turn", "binding": "binding"]
        let offer = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: body)
        body["inputAck"] = try XCTUnwrap(offer["inputID"])
        body["kind"] = "completed"
        let saved = root.appendingPathComponent("claude/\(manager.id)/turn-ends")
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: body).write(to: saved.appendingPathComponent("turn.json"))
        // The synthetic lead's minimal goal omits the on-disk ledger fields.
        // Save the conversation alone, as in a workspace without goals.
        var snapshot = c.state
        snapshot.sessions = [try XCTUnwrap(c.topManager)]
        snapshot.goals = []
        let copy = root.appendingPathComponent("copy.sqlite")
        try Store(url: copy).save(snapshot)
        c.state = try Store(url: copy).load()
        XCTAssertEqual(c.topManager?.pendingClaudeInput, ["Already seen"])
        _ = c.recoverClaudeTurnEnds(0)
        XCTAssertNil(c.topManager?.pendingClaudeInput)
        XCTAssertNil(c.topManager?.activeTurn)
    }

    @MainActor func testNewHumanSendIncludesOlderPendingInputFirstAfterARevisionRace() async throws {
        let (c, root, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["commands"])
        let heartbeat = beat(c, manager.id); defer { heartbeat.cancel() }
        c.state.sessions[0].activeTurn = "running"; c.state.sessions[0].activity = "Running"
        try await c.messageGoalManager("First plan")
        idle(c, manager.id)
        c.restoringSessionIDs.insert(manager.id)
        let racing = Task { @MainActor in await c.deliverClaudeInput(manager.id) }
        try await Task.sleep(for: .milliseconds(40))
        c.state.sessions[0].revision += 1
        c.restoringSessionIDs.remove(manager.id)
        await racing.value
        XCTAssertNil(c.errorMessage)
        XCTAssertEqual(c.topManager?.pendingClaudeInput, ["First plan"])
        let sending = Task { @MainActor in try await c.messageGoalManager("Then book") }
        let found = try await command(c, manager.id)
        let prompt = try XCTUnwrap(found)
        XCTAssertTrue(string(prompt["text"]).contains("First plan\n\nThen book"))
        _ = try await c.claudeRequest(manager.id, operation: "ack", body: ["id": string(prompt["id"]), "result": ["turn": ["id": "next"]], "binding": "binding"])
        _ = try await sending.value
        await c.deliverClaudeInput(manager.id)
        XCTAssertNil(c.topManager?.pendingClaudeInput)
        XCTAssertEqual(turns(c, manager.id).count, 1)
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["First plan", "Then book"])
    }

    @MainActor func testClaudeTurnEndsBeforeNextToolResult() async throws {
        let (c, root, manager, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["commands"])
        let heartbeat = beat(c, manager.id); defer { heartbeat.cancel() }
        c.state.sessions[0].activeTurn = "running"; c.state.sessions[0].activity = "Running"
        try await c.messageGoalManager("One more")
        // The response never reaches the plugin. It cannot acknowledge it.
        let lost = try await c.claudeRequest(manager.id, operation: "next-step-mail", body: ["threadId": manager.threadID, "turnId": "running", "binding": "binding"])
        XCTAssertNotNil(lost["inputID"])
        XCTAssertEqual(c.topManager?.pendingClaudeInput, ["One more"])
        _ = try await c.claudeRequest(manager.id, operation: "event", body: ["kind": "completed", "turnId": "running", "threadId": manager.threadID, "status": "completed", "output": "First answer", "binding": "binding"])
        let found = try await command(c, manager.id)
        let prompt = try XCTUnwrap(found)
        XCTAssertTrue(string(prompt["text"]).contains("One more"))
        _ = try await c.claudeRequest(manager.id, operation: "ack", body: ["id": string(prompt["id"]), "result": ["turn": ["id": "next"]], "binding": "binding"])
        await c.deliverClaudeInput(manager.id)
        XCTAssertNil(c.state.sessions[0].pendingClaudeInput)
        XCTAssertEqual(turns(c, manager.id).count, 1)
        XCTAssertEqual(c.managerDiscussion.filter { $0.body == "One more" }.count, 1)
    }

    // MARK: Claude goal manager

    @MainActor private func claudeManager(_ c: Coordinator, _ manager: Session, features: [String]) async throws {
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudeProjectsDirectory = c.directory.appendingPathComponent("projects")
        c.terminalPromptAckTimeout = 0.3
        let i = index(c, manager.id)
        c.state.sessions[i].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        c.claudePlugins[manager.id] = c.directory.appendingPathComponent("binding")
        _ = try await c.claudeRequest(manager.id, operation: "ready", body: ["threadId": manager.threadID, "binding": "binding", "features": features])
        _ = try await c.claudeRequest(manager.id, operation: "poll", body: ["threadId": manager.threadID, "binding": "binding", "turnId": NSNull(), "instance": "i1", "commands": [], "idle": true, "held": [:]])
        idle(c, manager.id)
    }
    @MainActor private func beat(_ c: Coordinator, _ id: String) -> Task<Void, Never> {
        Task { @MainActor in while !Task.isCancelled { c.claudeHeartbeats[id] = Date(); try? await Task.sleep(for: .milliseconds(20)) } }
    }
    @MainActor private func command(_ c: Coordinator, _ id: String) async throws -> Object? {
        for _ in 0..<200 { if let first = c.claudeCommands[id]?.first { return first }; try await Task.sleep(for: .milliseconds(5)) }
        return nil
    }

    /// Claude Code's own prompt box is checked by its plugin just before the prompt is submitted;
    /// text there refuses it, and the message waits, as one that was never sent.
    @MainActor func testAClaudeGoalManagerIsPromptedOnlyIntoAnEmptyPromptBox() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["quiesce", "cronList", "commands", "emptyPromptBox"])
        let heartbeat = beat(c, manager.id); defer { heartbeat.cancel() }
        let sent = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Hand-off request")
        XCTAssertNil(c.idleMailHold(manager.id))
        let delivery = Task { @MainActor in await c.deliverIdleMail(now: self.later) }
        let promptFound = try await command(c, manager.id); let prompt = try XCTUnwrap(promptFound)
        XCTAssertEqual(prompt["emptyPromptBox"] as? Bool, true)
        XCTAssertTrue(string(prompt["text"]).contains("Hand-off request"))
        _ = try await c.claudeRequest(manager.id, operation: "ack", body: ["id": string(prompt["id"]), "error": "Error: There's text in the prompt box; the prompt was not submitted", "binding": "binding"])
        await delivery.value
        XCTAssertEqual(c.state.supervisorUpdates?.first { $0.id == string(sent["message_id"]) }?.delivery, "pending", "Refused, so never sent")
        XCTAssertEqual(c.state.receipts.last?.state, "Not delivered")
        XCTAssertTrue(c.idleMailHold(manager.id)?.contains("prompt box") == true, c.idleMailHold(manager.id) ?? "")

        // A minute later the box is empty and it goes out; other agents' prompts aren't checked.
        c.idleMailRetry[manager.id] = nil
        let again = Task { @MainActor in await c.deliverIdleMail(now: self.later.addingTimeInterval(61)) }
        let secondFound = try await command(c, manager.id); let second = try XCTUnwrap(secondFound)
        _ = try await c.claudeRequest(manager.id, operation: "ack", body: ["id": string(second["id"]), "result": ["turn": ["id": "t2"]], "binding": "binding"])
        await again.value
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "delivered")
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
    }

    @MainActor func testAnOlderPluginThatCantCheckThePromptBoxIsntPrompted() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["quiesce", "cronList", "commands"])
        let heartbeat = beat(c, manager.id); defer { heartbeat.cancel() }
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Hello")
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertTrue(c.idleMailHold(manager.id)?.contains("prompt box") == true, c.idleMailHold(manager.id) ?? "")
    }

    /// #406: a delivery whose outcome is unknown counts as not delivered: nothing waits behind it, and
    /// it goes again with what came after it, saying it may repeat.
    @MainActor func testAnUnknownDeliveryHoldsNothingBack() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await claudeManager(c, manager, features: ["quiesce", "cronList", "emptyPromptBox"])
        let heartbeat = beat(c, manager.id); defer { heartbeat.cancel() }
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Lost in transit")
        await c.deliverIdleMail(now: later)  // never acknowledged
        XCTAssertEqual(c.state.receipts.last?.state, "Outcome unknown")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending"); XCTAssertEqual(c.state.supervisorUpdates?.first?.uncertainSends, 1)
        _ = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Behind it")
        idle(c, manager.id)
        let again = Task { @MainActor in await c.deliverIdleMail(now: self.later.addingTimeInterval(61)) }
        let promptFound = try await command(c, manager.id); let prompt = try XCTUnwrap(promptFound)
        let text = string(prompt["text"])
        XCTAssertTrue(text.hasPrefix(Coordinator.resendNote) && text.contains("Lost in transit") && text.contains("Behind it"), text)
        _ = try await c.claudeRequest(manager.id, operation: "ack", body: ["id": string(prompt["id"]), "result": ["turn": ["id": "t3"]], "binding": "binding"])
        await again.value
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.delivery == "delivered" })
    }

    /// Messages saved before #393 have no readAt; a saved one keeps it.
    func testOldMessagesDecodeWithoutReadAt() throws {
        let old = #"{"id":"m1","sourceID":"a","managerID":"b","kind":"Message","detail":"hi","delivery":"pending","createdAt":0}"#
        let decoded = try JSONDecoder().decode(SupervisorUpdate.self, from: Data(old.utf8))
        XCTAssertNil(decoded.readAt); XCTAssertEqual(decoded.delivery, "pending")
        var read = decoded; read.readAt = Date(timeIntervalSince1970: 5)
        XCTAssertEqual(try JSONDecoder().decode(SupervisorUpdate.self, from: JSONEncoder().encode(read)).readAt, read.readAt)
    }

    @MainActor func testToolDescriptionAndSenderNoteNoLongerSayNoTurnStarts() {
        let send = Coordinator.communicationTools.first { string($0["name"]) == "ymux_send_message" }
        let text = string(send?["description"])
        XCTAssertFalse(text.contains("no delivery turn starts"), text)
        XCTAssertTrue(text.contains("goal manager"), text)
        XCTAssertFalse(Coordinator.managerMailDeliveryNote.contains("No turn is started"))
    }

    #if canImport(JavaScriptCore)
    @MainActor func testPluginEmitsAnOfferOnceAcrossConcurrentYmuxAndNativeToolResults() throws {
        let p = ClaudeOwnerRecoveryTests.PluginHooks()
        p.fire("turn.start", ["turnId": "main", "text": "go"]); _ = p.take()
        p.context.evaluateScript("""
        var answers = [];
        responses.result = {result:{success:true,contentItems:[{text:'goals'}]},inputID:'one',text:'Human A'};
        responses['next-step-mail'] = {inputID:'one',text:'Human A'};
        function runCall(tool, id) {
          const e = {tool,tool_use_id:id};
          hooks['tool.call'][0].handler($, e, async () => ({result:'native',context:['earlier']})).then(r => answers.push(r));
        }
        runCall('mcp__ymux__ymux_list_goals', 'tool1');
        runCall('mcp__ymux__ymux_list_goals', 'tool2');
        runCall('Read', 'tool3');
        """)
        XCTAssertEqual(p.context.evaluateScript("answers.length")?.toInt32(), 3)
        XCTAssertEqual(p.context.evaluateScript("answers.filter(a => (a.context || []).includes('Human A')).length")?.toInt32(), 1)
        XCTAssertTrue(p.context.evaluateScript("answers.some(a => a.result === 'goals' && (a.context || []).includes('Human A'))")?.toBool() == true)
        XCTAssertTrue(p.context.evaluateScript("answers.some(a => a.result === 'native' && a.context.includes('earlier'))")?.toBool() == true)
        p.context.evaluateScript("responses['next-step-mail'] = {inputID:'two',text:'Human B'}; runCall('Read','tool4')")
        let requests = p.take()
        XCTAssertTrue(requests.contains { $0.0 == "result" && string($0.1["turnId"]) == "main" })
        XCTAssertTrue(requests.contains { $0.0 == "next-step-mail" && string($0.1["inputAck"]) == "one" })
        XCTAssertTrue(p.context.evaluateScript("answers[3].context.join('/') === 'earlier/Human B'")?.toBool() == true)
        p.fire("turn.complete", ["turnId": "main", "answer": "done", "reason": "answer"])
        XCTAssertTrue(p.take().contains { $0.0 == "event" && string($0.1["inputAck"]) == "two" })
        XCTAssertTrue(p.failures.isEmpty, "\(p.failures)")
    }

    /// The plugin reads Claude Code's prompt box just before submitting a prompt that asks for an
    /// empty one, and refuses it when there's text or the box can't be read. Other prompts aren't checked.
    @MainActor func testThePluginRefusesAPromptOverTextInThePromptBox() throws {
        let hooks = ClaudeOwnerRecoveryTests.PluginHooks()
        XCTAssertTrue(ClaudeTransport.plugin.contains("'emptyPromptBox'"), "The plugin says it can check")
        func run(_ box: String, emptyPromptBox: Bool) -> (error: String?, submitted: [String]) {
            _ = hooks.take()
            hooks.context.evaluateScript("$.prompt.read = async () => { if (\(box == "throws" ? "true" : "false")) throw new Error('no prompt'); return {text: \(box == "throws" ? "''" : "'" + box + "'")}; };")
            hooks.context.evaluateScript("submitted = []; responses.poll = {configuration: {}, command: {id: 'c\(UUID().uuidString.prefix(6))', operation: 'prompt', text: 'mail', emptyPromptBox: \(emptyPromptBox)}}; poll($)")
            hooks.elapse()
            hooks.context.evaluateScript("responses.poll = {configuration: {}}")
            let ack = hooks.take().last { $0.0 == "ack" }?.1
            return (ack.map { string($0["error"]) }, (hooks.context.objectForKeyedSubscript("submitted").toArray() ?? []).map { String(describing: $0) })
        }
        let typed = run("half a sentence", emptyPromptBox: true)
        XCTAssertTrue(typed.error?.contains("prompt box") == true, typed.error ?? "nil"); XCTAssertEqual(typed.submitted, [])
        let unreadable = run("throws", emptyPromptBox: true)
        XCTAssertTrue(unreadable.error?.contains("prompt box") == true, unreadable.error ?? "nil"); XCTAssertEqual(unreadable.submitted, [])
        let empty = run("", emptyPromptBox: true)
        XCTAssertEqual(empty.error, ""); XCTAssertEqual(empty.submitted.count, 1)
        let unchecked = run("half a sentence", emptyPromptBox: false)
        XCTAssertEqual(unchecked.error, ""); XCTAssertEqual(unchecked.submitted.count, 1)
        XCTAssertEqual(hooks.failures, [])
    }
    #endif
}
