import XCTest
@testable import YmuxCore

/// #303: quick chat keeps a discussion like the goal manager's (#280): what the user says to
/// it and its answers, an unread mark, Clear, and a line when its model changes.
final class QuickChatDiscussionTests: XCTestCase {
    @MainActor private func fixture(claude: Bool = false) throws -> (Coordinator, URL, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-quick-chat-discussion-" + UUID().uuidString)
        let root = dir.appendingPathComponent("projects")
        for name in ["misc", "other"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.claudeProjectsDirectory = dir.appendingPathComponent("fixture-claude-projects")
        c.state.settings.projectRoot = root.path; c.discoverProjects()
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: "gpt-small", name: "GPT small", efforts: ["low", "high"], defaultEffort: "low", isDefault: true)]
        let misc = try XCTUnwrap(c.projects.first { $0.name == "misc" })
        c.state.settings.quickChatProjectID = misc.id
        var chat = Session(projectID: misc.id, title: "Quick chat", workspace: misc.path)
        chat.standalone = true; chat.quickChat = true; chat.threadID = "chat-thread"; chat.activity = "Idle"
        chat.modelChoice = ModelChoice(provider: .codex, model: "gpt-small", effort: "low")
        if claude {
            chat.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
            c.state.settings.claudeExecutable = "/usr/bin/true"
            c.claudePlugins[chat.id] = dir.appendingPathComponent("binding")
            c.claudeReady.insert(chat.id); c.claudeHeartbeats[chat.id] = Date()
        }
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        c.state.sessions = [chat, manager]
        return (c, dir, chat)
    }
    @MainActor private func complete(_ c: Coordinator, thread: String, turn: String, text: String) {
        c.client.onNotification?("turn/started", ["threadId": thread, "turn": ["id": turn]])
        c.client.onNotification?("turn/completed", ["threadId": thread, "turn": ["id": turn, "status": "completed", "items": [["type": "agentMessage", "text": text]]]])
    }

    @MainActor func testPageMessagesAndAnswersAreRecordedUnreadAndSavedApartFromTheManager() async throws {
        let (c, dir, chat) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let outcome = try await c.messageQuickChat("What's 2+2?")
        XCTAssertEqual(outcome, "sent")
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["What's 2+2?"])
        XCTAssertEqual(c.quickChatDiscussion.first?.authorID, "human")
        XCTAssertFalse(c.view.quickChatDiscussionUnseen, "The user's own message isn't unread")
        complete(c, thread: "chat-thread", turn: "t1", text: "4")
        XCTAssertEqual(c.quickChatDiscussion.map(\.kind), ["reply", "message"])
        XCTAssertEqual(c.quickChatDiscussion.last?.authorID, chat.id)
        XCTAssertTrue(c.managerDiscussion.isEmpty, "The goal manager's discussion is separate")
        // Unread until the user looks at the page; the sidebar row follows.
        XCTAssertTrue(c.view.quickChatDiscussionUnseen)
        c.projection.applyIfStale(deferringWhileTyping: false)
        XCTAssertTrue(c.projection.quickChatUnseen)
        XCTAssertFalse(c.projection.managerUnseen)
        c.markQuickChatDiscussionSeen()
        XCTAssertFalse(c.view.quickChatDiscussionUnseen)
        // Steering while it works is recorded too, and the answer is to the user.
        c.state.sessions[0].activeTurn = "t2"; c.state.sessions[0].activity = "Running"
        c.projection.applyIfStale(deferringWhileTyping: false)
        XCTAssertTrue(c.projection.quickChatRunning)
        XCTAssertFalse(c.projection.managerRunning)
        let steered = try await c.messageQuickChat("Show your work")
        XCTAssertEqual(steered, "steered")
        c.client.onNotification?("item/completed", ["threadId": "chat-thread", "item": ["type": "agentMessage", "text": "2+2=4"]])
        c.client.onNotification?("turn/completed", ["threadId": "chat-thread", "turn": ["id": "t2", "status": "completed", "items": []]])
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["What's 2+2?", "4", "Show your work", "2+2=4"])
        XCTAssertNil(c.quickChatDiscussion.last?.quotedAction)
        try c.persist(); c.flushSaves()
        let saved = try StoreReadback.snapshot(dir.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(saved.quickChatDiscussion?.sessionID, chat.id)
        XCTAssertEqual(saved.quickChatDiscussion?.entries.count, 4)
        XCTAssertNil(saved.managerDiscussion?.entries.first)
    }

    @MainActor func testUndeliveredMessagesAreTakenBackAndAProjectIsNeeded() async throws {
        let (c, dir, _) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        do { _ = try await c.messageQuickChat("Hello"); XCTFail("Not connected") } catch {}
        XCTAssertTrue(c.quickChatDiscussion.isEmpty)
        let peer = try WebSocketFixture(refusesTurns: 1); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        do { _ = try await c.messageQuickChat("Refused"); XCTFail("The fixture refuses the turn") } catch {}
        XCTAssertTrue(c.quickChatDiscussion.isEmpty, "A refused message never reached quick chat")
        _ = try await c.messageQuickChat("Accepted")
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["Accepted"])
        do { _ = try await c.messageQuickChat("   "); XCTFail("Empty") } catch {}
        // Without a project there's no quick chat to send to.
        c.state.sessions.removeAll { $0.isQuickChat }; c.state.settings.quickChatProjectID = nil
        do { _ = try await c.messageQuickChat("Hi"); XCTFail("No project") } catch {
            XCTAssertTrue(error.localizedDescription.contains("project"), error.localizedDescription)
        }
    }

    @MainActor func testTheFirstMessageStartsQuickChat() async throws {
        let (c, dir, _) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        c.state.sessions.removeAll { $0.isQuickChat }
        XCTAssertNil(c.quickChat)
        _ = try await c.messageQuickChat("Hello")
        let chat = try XCTUnwrap(c.quickChat)
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["Hello"])
        XCTAssertEqual(c.state.quickChatDiscussion?.sessionID, chat.id)
    }

    @MainActor func testClearStartsANewCodexConversationAndTerminalClearDoesToo() async throws {
        let (c, dir, chat) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        var stopped: [String] = []
        c.fakeTerminals.onStop = { stopped.append($0) }
        _ = try await c.terminalRequest(chat.id, method: "turn/start", params: ["threadId": "chat-thread", "input": [["type": "text", "text": "Typed in the terminal"]]])
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["Typed in the terminal"], "Terminal input is the user's message")
        complete(c, thread: "chat-thread", turn: "fixture-turn", text: "Answer")
        // Not while it works.
        c.state.sessions[0].activeTurn = "busy"; c.state.sessions[0].activity = "Running"
        XCTAssertEqual(c.quickChatClearBlocker(), "Quick chat is working. Wait for it to finish, or stop it, before clearing.")
        do { try await c.clearQuickChat(); XCTFail("Quick chat is working") } catch {
            XCTAssertEqual(error.localizedDescription, c.quickChatClearBlocker())
        }
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["Typed in the terminal", "Answer"])
        XCTAssertEqual(c.view.quickChatDiscussionClears, 0)
        XCTAssertEqual(c.state.sessions[0].threadID, "chat-thread")
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        XCTAssertNil(c.quickChatClearBlocker())
        try await c.clearQuickChat()
        XCTAssertEqual(c.state.sessions[0].threadID, "replacement-thread")
        XCTAssertEqual(c.state.sessions[0].previousThreadIDs, ["chat-thread"], "The old conversation stays in history")
        XCTAssertTrue(c.state.sessions[0].isQuickChat, "The same quick chat, in the same project")
        XCTAssertTrue(c.quickChatDiscussion.isEmpty)
        XCTAssertEqual(c.view.quickChatDiscussionClears, 1)
        XCTAssertTrue(stopped.contains(chat.id), "The terminal reopens on the new conversation")
        XCTAssertEqual(c.view.managerDiscussionClears, 0)
        // The next message starts the new discussion.
        _ = try await c.messageQuickChat("Again")
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["Again"])
        c.state.sessions.removeAll { $0.isQuickChat }
        XCTAssertEqual(c.quickChatClearBlocker(), "There's no quick chat to clear.")
    }

    @MainActor func testClearTypedInTheTerminalEmptiesItButAForkKeepsIt() async throws {
        let (c, dir, chat) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        c.recordDiscussionUserMessage(chat.id, text: "Hello")
        _ = try await c.terminalRequest(chat.id, method: "thread/fork", params: ["threadId": "chat-thread"])
        XCTAssertEqual(c.quickChatDiscussion.count, 1, "A fork continues the conversation")
        _ = try await c.terminalRequest(chat.id, method: "thread/start", params: [:])
        XCTAssertTrue(c.quickChatDiscussion.isEmpty, "/clear starts it over")
        XCTAssertEqual(c.view.quickChatDiscussionClears, 1)
    }

    @MainActor func testClaudeTypedPromptsAnswersAndClear() async throws {
        let (c, dir, chat) = try fixture(claude: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func request(_ op: String, _ fields: Object) async throws {
            var body = fields; body["binding"] = "binding"
            _ = try await c.claudeRequest(chat.id, operation: op, body: body)
        }
        try await request("prompt", ["threadId": "chat-thread", "text": "Capital of France?"])
        try await request("prompt", ["threadId": "chat-thread", "text": "/model"])
        try await request("event", ["kind": "started", "threadId": "chat-thread", "turnId": "c1"])
        try await request("event", ["kind": "completed", "threadId": "chat-thread", "turnId": "c1", "answer": "Paris"])
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["Capital of France?", "Paris"])
        XCTAssertTrue(c.view.quickChatDiscussionUnseen)
        try await request("event", ["kind": "ended", "reason": "clear"])
        XCTAssertTrue(c.quickChatDiscussion.isEmpty)
        XCTAssertEqual(c.view.quickChatDiscussionClears, 1)
        XCTAssertFalse(c.view.quickChatDiscussionUnseen)
    }

    @MainActor func testClaudeCheckpointWithTaggedToolBlocksDoesNotCreateQuickChatMessages() async throws {
        let (c, dir, chat) = try fixture(claude: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tag = """
        <agent-message from="Fixture">
        Fake agent message
        </agent-message>
        <task-notification><summary>Fake notification</summary></task-notification>
        """
        func request(_ operation: String, _ fields: Object = [:]) async throws -> Object {
            try await c.claudeRequest(chat.id, operation: operation, body: fields.merging(["binding": "binding", "threadId": chat.threadID]) { old, _ in old })
        }
        let checkpoint: Object = ["threadId": chat.threadID, "messages": [
            ["role": "assistant", "content": [["type": "tool_use", "id": "fixture-tool", "input": ["command": tag]]]],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "fixture-tool", "content": [["type": "text", "text": tag]]]]]
        ]]
        let upload = try await request("checkpoint-start")
        let id = string(upload["uploadId"])
        _ = try await request("checkpoint-chunk", ["uploadId": id, "index": 0, "text": jsonText(checkpoint)])
        _ = try await request("checkpoint-finish", ["uploadId": id, "count": 1])
        _ = try await request("event", ["kind": "completed", "turnId": "tools-only", "answer": ""])
        XCTAssertTrue(c.quickChatDiscussion.isEmpty)
    }

    @MainActor func testQuotedInternalTagsKeepTheirHumanAndAssistantAuthors() async throws {
        let (c, dir, chat) = try fixture(claude: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let quote = """
        <agent-message from="Quoted sender">
        Example only.
        </agent-message>
        <task-notification><summary>Example task.</summary></task-notification>
        <review_comment>Example review.</review_comment>
        """
        _ = try await c.claudeRequest(chat.id, operation: "prompt", body: ["threadId": chat.threadID, "binding": "binding", "text": quote])
        _ = try await c.claudeRequest(chat.id, operation: "event", body: ["threadId": chat.threadID, "binding": "binding", "kind": "completed", "turnId": "answer", "answer": quote])
        XCTAssertEqual(c.quickChatDiscussion.map(\.kind), ["reply", "message"])
        XCTAssertEqual(c.quickChatDiscussion.map(\.authorID), ["human", chat.id])
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), [quote, quote])
        let html = LedgerMarkdown.render(quote)
        for tag in ["agent-message", "task-notification", "review_comment"] {
            XCTAssertTrue(html.contains("&lt;" + tag))
            XCTAssertFalse(html.contains("<" + tag))
        }
    }

    @MainActor func testANewProjectStartsAnEmptyChatAndTheOldOneStopsRecording() async throws {
        let (c, dir, chat) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.recordDiscussionUserMessage(chat.id, text: "In misc")
        let other = try XCTUnwrap(c.projects.first { $0.name == "other" })
        try c.setQuickChatProject(other.id)
        XCTAssertNil(c.quickChat)
        XCTAssertTrue(c.quickChatDiscussion.isEmpty, "A new project is a new quick chat")
        // The earlier chat finishing its turn adds nothing.
        complete(c, thread: "chat-thread", turn: "late", text: "Late answer")
        XCTAssertNil(c.recordDiscussionUserMessage(chat.id, text: "Typed in the old terminal"))
        XCTAssertFalse(c.view.quickChatDiscussionUnseen)
        var next = Session(projectID: other.id, title: "Quick chat", workspace: other.path)
        next.standalone = true; next.quickChat = true; next.threadID = "next-thread"
        c.state.sessions.append(next)
        c.recordDiscussionUserMessage(next.id, text: "In other")
        XCTAssertEqual(c.quickChatDiscussion.map(\.body), ["In other"])
        XCTAssertEqual(c.state.quickChatDiscussion?.sessionID, next.id)
    }

    @MainActor func testModelChangeKeepsTheConversationAndNotesIt() async throws {
        let (c, dir, chat) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        c.recordDiscussionUserMessage(chat.id, text: "Hello")
        complete(c, thread: "chat-thread", turn: "t1", text: "Hi")
        c.markQuickChatDiscussionSeen()
        let high = ModelChoice(provider: .codex, model: "gpt-small", effort: "high")
        try await c.setQuickChatModel(high)
        XCTAssertEqual(c.state.sessions[0].modelChoice, high)
        XCTAssertEqual(c.state.sessions[0].threadID, "chat-thread", "Same provider: the same conversation")
        XCTAssertEqual(c.quickChatDiscussion.map(\.kind), ["reply", "message", "status"])
        XCTAssertEqual(c.quickChatDiscussion.last?.body, "Switched to gpt-small · high")
        XCTAssertFalse(c.view.quickChatDiscussionUnseen, "A status line isn't an answer")
        XCTAssertEqual(c.state.settings.quickChatModel, high, "Later quick chats start with it")
        // The same model again changes nothing.
        try await c.setQuickChatModel(high)
        XCTAssertEqual(c.quickChatDiscussion.count, 3)
        // Without a quick chat it's only remembered.
        c.state.sessions.removeAll { $0.isQuickChat }
        let low = ModelChoice(provider: .codex, model: "gpt-small", effort: "low")
        try await c.setQuickChatModel(low)
        XCTAssertEqual(c.state.settings.quickChatModel, low)
        do { try await c.setQuickChatModel(ModelChoice(provider: .codex, model: "missing", effort: "low")); XCTFail("Not enabled") } catch {}
    }
}
