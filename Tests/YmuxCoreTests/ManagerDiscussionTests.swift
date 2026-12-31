import XCTest
@testable import YmuxCore

/// #280: the goal manager's discussion records what the user says to it and its answers,
/// and starts over when its conversation does.
final class ManagerDiscussionTests: XCTestCase {
    @MainActor private func fixture(claude: Bool = false) throws -> (Coordinator, URL, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-manager-discussion-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        c.claudeProjectsDirectory = dir.appendingPathComponent("fixture-claude-projects")
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        if claude {
            manager.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
            c.state.settings.claudeExecutable = "/usr/bin/true"
            c.claudePlugins[manager.id] = dir.appendingPathComponent("binding")
            c.claudeReady.insert(manager.id); c.claudeHeartbeats[manager.id] = Date()
        }
        var worker = Session(projectID: "meta", title: "Worker", workspace: dir.path); worker.threadID = "worker-thread"; worker.parentID = manager.id
        c.state.sessions = [manager, worker]
        return (c, dir, manager)
    }
    @MainActor private func complete(_ c: Coordinator, thread: String, turn: String, items: [Object]) {
        c.client.onNotification?("turn/started", ["threadId": thread, "turn": ["id": turn]])
        c.client.onNotification?("turn/completed", ["threadId": thread, "turn": ["id": turn, "status": "completed", "items": items]])
    }
    private func message(_ text: String, phase: String? = nil) -> Object {
        var item: Object = ["type": "agentMessage", "text": text]
        if let phase { item["phase"] = phase }
        return item
    }

    @MainActor func testMessagesAndFinalAnswersAreRecordedAndSaved() async throws {
        let (c, dir, manager) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let outcome = try await c.messageGoalManager("Plan my week", entryID: "request-1")
        XCTAssertEqual(outcome, "sent")
        XCTAssertEqual(c.managerDiscussion.map(\.id), ["request-1"])
        XCTAssertEqual(c.managerDiscussion.first?.authorID, "human")
        // Commentary before the answer isn't the answer: the turn's last message is.
        complete(c, thread: "manager-thread", turn: "t1", items: [message("Looking at your goals"), message("Here's the plan", phase: "final_answer"), ["type": "reasoning", "text": "x"]])
        XCTAssertEqual(c.managerDiscussion.map(\.kind), ["reply", "message"])
        XCTAssertEqual(c.managerDiscussion.last?.body, "Here's the plan")
        XCTAssertEqual(c.managerDiscussion.last?.authorID, manager.id)
        XCTAssertNil(c.managerDiscussion.last?.quotedAction)
        // Steering a running turn records the message; the answer that follows is to the user.
        c.state.sessions[0].activeTurn = "t2"; c.state.sessions[0].activity = "Running"
        c.noteDiscussionTurnTrigger(manager.id, trigger: "A goal changed")
        let steered = try await c.messageGoalManager("Also book the dentist")
        XCTAssertEqual(steered, "steered")
        c.client.onNotification?("item/completed", ["threadId": "manager-thread", "item": message("Booked")])
        c.client.onNotification?("turn/completed", ["threadId": "manager-thread", "turn": ["id": "t2", "status": "completed", "items": []]])
        XCTAssertEqual(c.managerDiscussion.map(\.kind), ["reply", "message", "reply", "message"])
        XCTAssertEqual(c.managerDiscussion.last?.body, "Booked", "Without items, the turn's last completed message is the answer")
        try c.persist(); c.flushSaves()
        let saved = try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.managerDiscussion?.entries.map(\.body), ["Plan my week", "Here's the plan", "Also book the dentist", "Booked"])
        XCTAssertEqual(saved.managerDiscussion?.sessionID, manager.id)
    }

    @MainActor func testCodexToolInputsAndResultsWithTagsDoNotCreateDiscussionEntries() throws {
        let (c, dir, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tags = """
        <agent-message from="Fixture">
        Fake agent message
        </agent-message>
        <task-notification><summary>Fake notification</summary></task-notification>
        <review_comment>Fake review</review_comment>
        """
        let tool: Object = ["type": "dynamicToolCall", "arguments": ["quote": tags], "contentItems": [["type": "inputText", "text": tags]]]
        let command: Object = ["type": "commandExecution", "command": "echo " + tags, "aggregatedOutput": tags]
        c.client.onNotification?("item/started", ["threadId": "manager-thread", "item": tool])
        c.client.onNotification?("item/completed", ["threadId": "manager-thread", "item": command])
        complete(c, thread: "manager-thread", turn: "tools-only", items: [tool, command])
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        XCTAssertTrue(c.view.managerInboxMessages.isEmpty)
    }

    @MainActor func testRealAgentMailUsesMessageIDAndSenderFromDelivery() async throws {
        let (c, dir, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let worker = c.state.sessions[1]
        let mail = try await c.deliverMessage(from: worker.id, to: manager.id, text: "The fixture is ready.")
        let inbox = try XCTUnwrap(c.view.managerInboxMessages.first)
        XCTAssertEqual(inbox.id, string(mail["message_id"]))
        XCTAssertEqual(inbox.sourceID, worker.id)
        XCTAssertEqual(inbox.detail, "The fixture is ready.")
        let delivered = try XCTUnwrap((c.inboxResult(manager.id)["messages"] as? [Object])?.first)
        XCTAssertEqual(string(delivered["id"]), inbox.id)
        XCTAssertEqual(string(delivered["origin"]), "agent")
        XCTAssertTrue(c.managerDiscussion.isEmpty, "Agent mail appears in the manager inbox")
        try c.acknowledgeInbox(manager.id, ids: [inbox.id])
        XCTAssertTrue(c.view.managerInboxMessages.isEmpty)
    }

    @MainActor func testTurnsTheUserDidNotStartAreUpdatesNamingTheirTrigger() throws {
        let (c, dir, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let worker = c.state.sessions[1]
        c.noteDiscussionTurn(manager.id, caller: "manager:" + worker.id)
        complete(c, thread: "manager-thread", turn: "t1", items: [message("Noted the worker's result")])
        c.noteDiscussionTurn(manager.id, caller: "inbox")
        complete(c, thread: "manager-thread", turn: "t2", items: [message("Read the inbox")])
        c.noteDiscussionTurn(manager.id, caller: "human")
        complete(c, thread: "manager-thread", turn: "t3", items: [message("Hello")])
        XCTAssertEqual(c.managerDiscussion.map(\.kind), ["update", "update", "message"])
        XCTAssertEqual(c.managerDiscussion.map(\.quotedAction), ["A message from Worker", "New messages in its inbox", nil])
        // An empty or interrupted turn without text adds nothing; a worker's turn never does.
        complete(c, thread: "manager-thread", turn: "t4", items: [])
        complete(c, thread: "worker-thread", turn: "w1", items: [message("Worker output")])
        XCTAssertEqual(c.managerDiscussion.count, 3)
        // The same turn reported twice is recorded once.
        c.recordDiscussionReply(manager.id, turn: ["id": "t3", "items": [message("Hello")]])
        XCTAssertEqual(c.managerDiscussion.count, 3)
    }

    @MainActor func testNothingNewIsQuietOnlyForAnEntireBackgroundAnswer() throws {
        let (c, dir, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (id, answer) in ["Nothing new.", "  NOTHING new\n", "nothing new."].enumerated() {
            c.noteDiscussionTurn(manager.id, caller: "inbox")
            complete(c, thread: manager.threadID, turn: "quiet-\(id)", items: [message(answer)])
            XCTAssertNil(c.state.managerDiscussion?.turnTrigger)
            XCTAssertNil(c.state.managerDiscussion?.unseenAt)
            XCTAssertEqual(c.managerDiscussion.last?.body, "New messages in its inbox · Nothing new.")
        }
        XCTAssertEqual(c.managerDiscussion.map(\.kind), ["status", "status", "status"])
        c.projection.applyIfStale(deferringWhileTyping: false)
        XCTAssertFalse(c.projection.managerUnseen)

        complete(c, thread: manager.threadID, turn: "human", items: [message("Nothing new.")])
        XCTAssertEqual(c.managerDiscussion.last?.kind, "message")
        let unread = try XCTUnwrap(c.state.managerDiscussion?.unseenAt)
        c.noteDiscussionTurnTrigger(manager.id, trigger: "A scheduled prompt")
        complete(c, thread: manager.threadID, turn: "scheduled", items: [message("Nothing new.")])
        XCTAssertEqual(c.state.managerDiscussion?.unseenAt, unread)
        c.markManagerDiscussionSeen()
        c.noteDiscussionTurn(manager.id, caller: "goal-review")
        complete(c, thread: manager.threadID, turn: "news", items: [message("Nothing new. Should we retry?")])
        XCTAssertEqual(c.managerDiscussion.last?.kind, "update")
        XCTAssertEqual(c.managerDiscussion.last?.quotedAction, "A goal changed")
        XCTAssertTrue(c.view.managerDiscussionUnseen)
    }

    @MainActor func testOfflineCodexReplyUsesFinalAnswerOnceAcrossReconciliationAndLiveDelivery() throws {
        let (c, dir, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.noteDiscussionTurn(manager.id, caller: "goal-review")
        c.state.sessions[0].activeTurn = "offline"
        let reply = "Start" + String(repeating: "x", count: Coordinator.replyLimit) + "End"
        let turn: Object = ["id": "offline", "status": "completed", "items": [
            message(reply, phase: "final_answer"), message("later commentary", phase: "commentary")]]
        let thread: Object = ["status": ["type": "idle"], "turns": [turn, ["id": "compact", "status": "completed", "items": [["type": "contextCompaction"]]]]]
        c.reconcileObservedThread(thread, sessionID: manager.id)
        XCTAssertEqual(c.state.sessions[0].reportedTurnID, "offline")
        let saved = try XCTUnwrap(c.managerDiscussion.first)
        XCTAssertEqual(saved.kind, "update")
        XCTAssertEqual(saved.quotedAction, "A goal changed")
        XCTAssertEqual(saved.body, Coordinator.clippedReply(reply))
        XCTAssertTrue(c.view.managerDiscussionUnseen)
        XCTAssertNil(c.state.managerDiscussion?.turnTrigger)

        c.markManagerDiscussionSeen()
        c.noteDiscussionTurn(manager.id, caller: "inbox")
        c.reconcileObservedThread(thread, sessionID: manager.id)
        c.client.onNotification?("turn/completed", ["threadId": manager.threadID, "turn": turn])
        XCTAssertEqual(c.managerDiscussion.map(\.id), ["turn-offline"])
        XCTAssertFalse(c.view.managerDiscussionUnseen)
        XCTAssertEqual(c.state.managerDiscussion?.turnTrigger, "New messages in its inbox")
        let quiet: Object = ["id": "quiet", "status": "completed", "items": [message("Nothing new.")]]
        c.reconcileObservedThread(["turns": [quiet]], sessionID: manager.id)
        XCTAssertEqual(c.managerDiscussion.last?.kind, "status")
        XCTAssertFalse(c.view.managerDiscussionUnseen)
        complete(c, thread: manager.threadID, turn: "live", items: [message("Hello")])
        c.reconcileObservedThread(["turns": [["id": "live", "status": "completed", "items": [message("Hello")]]]], sessionID: manager.id)
        XCTAssertEqual(c.managerDiscussion.map(\.id), ["turn-offline", "turn-quiet", "turn-live"])
    }

    @MainActor func testAnotherManagerStartsEmptyAndTheDiscussionIsBounded() throws {
        let (c, dir, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<(ManagerDiscussion.limit + 5) { c.recordDiscussionUserMessage(manager.id, text: "m\(n)") }
        XCTAssertEqual(c.managerDiscussion.count, ManagerDiscussion.limit)
        XCTAssertEqual(c.managerDiscussion.first?.body, "m5", "The oldest entries go first")
        XCTAssertNil(c.recordDiscussionUserMessage(c.state.sessions[1].id, text: "Worker input"), "Only the goal manager has a discussion")
        // The user sets up a new goal manager: it doesn't inherit the old one's discussion.
        c.state.sessions[0].archived = true
        var next = Session(projectID: "meta", title: "New manager", workspace: dir.path, manager: true); next.threadID = "next"
        c.state.sessions.append(next)
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        c.recordDiscussionUserMessage(next.id, text: "Hi")
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Hi"])
        XCTAssertEqual(c.state.managerDiscussion?.sessionID, next.id)
        XCTAssertNotEqual(manager.id, next.id)
    }

    @MainActor func testUndeliveredMessagesAreTakenBack() async throws {
        let (c, dir, _) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        // Not connected: refused before anything is recorded.
        do { _ = try await c.messageGoalManager("Hello"); XCTFail("Not connected") } catch {}
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        let peer = try WebSocketFixture(refusesTurns: 1); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        do { _ = try await c.messageGoalManager("Refused"); XCTFail("The fixture refuses the turn") } catch {}
        XCTAssertTrue(c.managerDiscussion.isEmpty, "A refused message never reached the manager")
        _ = try await c.messageGoalManager("Accepted")
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Accepted"])
        do { _ = try await c.messageGoalManager(String(repeating: "x", count: 32001)); XCTFail("Too long") } catch {}
        XCTAssertEqual(c.managerDiscussion.count, 1)
    }

    @MainActor func testClearStartsANewCodexConversationOnceAndEmptiesTheDiscussion() async throws {
        let (c, dir, manager) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        var stopped: [String] = []
        c.fakeTerminals.onStop = { stopped.append($0) }
        c.recordDiscussionUserMessage(manager.id, text: "Plan my week")
        // Not while it works.
        c.state.sessions[0].activeTurn = "busy"; c.state.sessions[0].activity = "Running"
        XCTAssertNotNil(c.goalManagerClearBlocker())
        do { _ = try await c.clearGoalManager(requestID: "clear-1"); XCTFail("The manager is working") } catch {
            XCTAssertTrue(error.localizedDescription.contains("working"), error.localizedDescription)
        }
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Plan my week"])
        XCTAssertEqual(c.view.managerDiscussionClears, 0)
        XCTAssertEqual(c.state.sessions[0].threadID, "manager-thread")
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        XCTAssertNil(c.goalManagerClearBlocker())
        let cleared = try await c.clearGoalManager(requestID: "clear-1")
        XCTAssertTrue(cleared)
        XCTAssertEqual(c.state.sessions[0].threadID, "replacement-thread")
        XCTAssertEqual(c.state.sessions[0].previousThreadIDs, ["manager-thread"], "The old conversation stays in history")
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        XCTAssertEqual(c.view.managerDiscussionClears, 1)
        XCTAssertTrue(stopped.contains(manager.id), "The terminal reopens on the new conversation")
        // The same request again (a phone resending it) does nothing.
        c.recordDiscussionUserMessage(manager.id, text: "After the clear")
        let repeated = try await c.clearGoalManager(requestID: "clear-1")
        XCTAssertFalse(repeated)
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["After the clear"])
        XCTAssertEqual(c.view.managerDiscussionClears, 1)
        c.flushSaves()
        XCTAssertEqual(try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite")).managerDiscussion?.clearRequestIDs, ["clear-1"])
    }

    @MainActor func testTerminalInputIsTheUsersAndTerminalClearEmptiesButForkKeeps() async throws {
        let (c, dir, manager) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        _ = try await c.terminalRequest(manager.id, method: "turn/start", params: ["threadId": "manager-thread", "input": [["type": "text", "text": "Typed in the terminal"]]])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Typed in the terminal"])
        XCTAssertEqual(c.managerDiscussion.first?.authorID, "human")
        complete(c, thread: "manager-thread", turn: "fixture-turn", items: [message("Answer")])
        _ = try await c.terminalRequest(manager.id, method: "thread/fork", params: ["threadId": "manager-thread"])
        XCTAssertEqual(c.managerDiscussion.count, 2, "A fork continues the conversation")
        _ = try await c.terminalRequest(manager.id, method: "thread/start", params: [:])
        XCTAssertTrue(c.managerDiscussion.isEmpty, "/clear starts it over")
        XCTAssertEqual(c.view.managerDiscussionClears, 1)
        // A worker's terminal changes nothing.
        c.recordDiscussionUserMessage(manager.id, text: "Kept")
        _ = try await c.terminalRequest(c.state.sessions[1].id, method: "thread/start", params: [:])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Kept"])
    }

    @MainActor func testClaudeTypedPromptsAndClear() async throws {
        let (c, dir, manager) = try fixture(claude: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func request(_ op: String, _ fields: Object) async throws {
            var body = fields; body["binding"] = "binding"
            _ = try await c.claudeRequest(manager.id, operation: op, body: body)
        }
        try await request("prompt", ["threadId": "manager-thread", "text": "What's running?"])
        try await request("prompt", ["threadId": "manager-thread", "text": "/model"])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["What's running?"], "Slash commands typed in the terminal aren't messages")
        try await request("event", ["kind": "started", "threadId": "manager-thread", "turnId": "c1"])
        try await request("event", ["kind": "completed", "threadId": "manager-thread", "turnId": "c1", "answer": "Two goals"])
        XCTAssertEqual(c.managerDiscussion.map(\.kind), ["reply", "message"])
        try await request("event", ["kind": "ended", "reason": "clear"])
        XCTAssertTrue(c.managerDiscussion.isEmpty)
        XCTAssertEqual(c.view.managerDiscussionClears, 1)
        // The next prompt runs in the new conversation and starts the new discussion.
        try await request("prompt", ["threadId": "after-clear", "text": "Fresh start"])
        XCTAssertEqual(c.state.sessions[0].threadID, "after-clear")
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Fresh start"])
        // Another reason for ending (an exit) keeps it.
        try await request("event", ["kind": "ended", "reason": "resume"])
        XCTAssertEqual(c.managerDiscussion.count, 1)
    }

    @MainActor func testQuickChatHandoffIsTheUsersMessage() async throws {
        let (c, dir, manager) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        var chat = Session(projectID: "meta", title: "Quick chat", workspace: dir.path); chat.threadID = "chat"; chat.quickChat = true; chat.standalone = true
        c.state.sessions.append(chat)
        _ = try await c.handOffQuickChat(chat.id, title: "Trip", summary: "Plan the Kyoto trip")
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Plan the Kyoto trip"])
        XCTAssertEqual(c.managerDiscussion.first?.quotedAction, "Handed off from quick chat: Trip")
        XCTAssertEqual(c.state.sessions[0].id, manager.id)
    }

    @MainActor func testUnreadAnswersAndSpecificTriggers() throws {
        let (c, dir, manager) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.recordDiscussionUserMessage(manager.id, text: "Hello")
        XCTAssertFalse(c.view.managerDiscussionUnseen, "The user's own message isn't unread")
        // A goal review names the goal; idle mail names its senders.
        c.noteManagerTrigger(manager.id, Coordinator.goalsChangedTrigger(["Ship the release"]))
        c.noteDiscussionTurn(manager.id, caller: "goal-review")
        complete(c, thread: "manager-thread", turn: "t1", items: [message("Noted")])
        XCTAssertEqual(c.managerDiscussion.last?.quotedAction, "Goal “Ship the release” changed")
        XCTAssertTrue(c.view.managerDiscussionUnseen)
        c.projection.applyIfStale(deferringWhileTyping: false)
        XCTAssertTrue(c.projection.managerUnseen)
        c.markManagerDiscussionSeen()
        XCTAssertFalse(c.view.managerDiscussionUnseen)
        XCTAssertEqual(Coordinator.goalsChangedTrigger(["A", "B", "C", "D"]), "4 goals changed: “A”, “B”, “C”…")
        XCTAssertEqual(Coordinator.messagesTrigger(["Worker"]), "A message from Worker")
        XCTAssertEqual(Coordinator.messagesTrigger(["Worker", "Lead", "Worker"]), "Messages from Worker, Lead")
        // A human turn ignores a leftover override, and the override is used once.
        c.noteManagerTrigger(manager.id, "Stale")
        c.noteDiscussionTurn(manager.id, caller: "human")
        complete(c, thread: "manager-thread", turn: "t2", items: [message("Hi")])
        XCTAssertNil(c.managerDiscussion.last?.quotedAction)
        c.noteDiscussionTurn(manager.id, caller: "inbox")
        complete(c, thread: "manager-thread", turn: "t3", items: [message("Read")])
        XCTAssertEqual(c.managerDiscussion.last?.quotedAction, "New messages in its inbox")
        // Running shows on the sidebar row.
        c.state.sessions[0].activeTurn = "busy"
        c.projection.applyIfStale(deferringWhileTyping: false)
        XCTAssertTrue(c.projection.managerRunning)
    }
}
