import XCTest
import YmuxProtocol
@testable import YmuxCore

/// Questions a Codex agent asks without waiting for the answer (`request_user_input_async`): the item they come as, the
/// message that answers them, and how long ymux's card stays.
final class CodexQuestionTests: XCTestCase {
    /// An app-server that notes what it's sent. `refuse` answers a request with an error instead.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(method: String, params: Object)] = []
        var refuse: @Sendable (String, Object) -> String? = { _, _ in nil }
        var results: [String: Object] = [:]
        /// Requests it takes without ever replying.
        var silent: Set<String> = []
        func sent(_ method: String) -> [Object] { lock.withLock { log.filter { $0.method == method }.map(\.params) } }
        func texts() -> [String] { lock.withLock { log.filter { ["turn/start", "turn/steer"].contains($0.method) }.map { Coordinator.userText(["content": $0.params["input"] ?? []]) } } }
        final class Socket: RPCSocket, @unchecked Sendable {
            let server: Server; let lock = NSLock(); var ready: [Data] = []; var waiting: CheckedContinuation<Data, Error>?; var closed = false
            init(_ server: Server) { self.server = server }
            func send(_ text: String) async throws {
                guard let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, let id = body["id"], let method = body["method"] as? String else { return }
                let params = object(body["params"])
                server.lock.withLock { server.log.append((method, params)) }
                if server.silent.contains(method) { return }
                let reply: Object = server.refuse(method, params).map { ["id": id, "error": ["code": -32600, "message": $0]] } ?? ["id": id, "result": server.results[method] ?? [:]]
                let data = try JSONSerialization.data(withJSONObject: reply)
                let next = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                    if let waiting { self.waiting = nil; return waiting }
                    ready.append(data); return nil
                }
                next?.resume(returning: data)
            }
            func receive() async throws -> Data {
                try await withCheckedThrowingContinuation { continuation in
                    let now = lock.withLock { () -> Result<Data, Error>? in
                        if !ready.isEmpty { return .success(ready.removeFirst()) }
                        if closed { return .failure(CancellationError()) }
                        waiting = continuation; return nil
                    }
                    if let now { continuation.resume(with: now) }
                }
            }
            func close() { lock.withLock { closed = true; defer { waiting = nil }; return waiting }?.resume(throwing: CancellationError()) }
        }
    }

    @MainActor private func workspace(connected: Bool = true) async throws -> (Coordinator, Server, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-asked-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir), server = Server()
        if connected {
            c.client.openSocket = { _ in Server.Socket(server) }
            try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test")
        }
        var lead = Session(projectID: dir.path, title: "Goal · Ship", workspace: dir.path, manager: true), worker = Session(projectID: dir.path, title: "Worker", workspace: dir.path)
        var goal = Goal(managerID: lead.id, title: "Ship"); goal.automaticOwner = true; goal.coordinatorGeneration = 1; goal.projectIDs = [dir.path]
        lead.threadID = "lead"; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1; lead.activity = "Idle"
        worker.threadID = "worker"; worker.goalID = goal.id; worker.parentID = lead.id; worker.activity = "Running"; worker.activeTurn = "t1"; worker.intent = "Work"
        c.state.sessions = [lead, worker]; c.state.goals = [goal]
        try c.persist()
        return (c, server, dir)
    }
    private static func item(_ id: String = "call_1", _ questions: [Object] = [["title": "Which branch?", "options": ["main", "next"]]]) -> Object {
        ["type": "agentMessage", "id": id, "delivery": "async", "phase": "final_answer", "text": "Which branch?\n- main\n- next", "questions": questions]
    }
    /// Codex sends the item started and completed at once.
    @MainActor private func ask(_ c: Coordinator, thread: String = "worker", _ item: Object = CodexQuestionTests.item()) {
        for method in ["item/started", "item/completed"] { c.client.onNotification?(method, ["threadId": thread, "turnId": "t1", "item": item]) }
    }
    @MainActor private func says(_ c: Coordinator, thread: String = "worker", _ text: String) {
        c.client.onNotification?("item/started", ["threadId": thread, "turnId": "t1", "item": ["type": "userMessage", "id": "u", "content": [["type": "text", "text": text]]]])
    }
    @MainActor private func worker(_ c: Coordinator) -> Session { c.state.sessions.first { $0.title == "Worker" }! }

    // MARK: The message

    /// Byte for byte what Codex's terminal sends (`AnsweredQuestion` in codex 0.180.0), so every client knows it as an answer.
    func testAnAnswerIsWrittenAsCodexsOwnClientsWriteIt() throws {
        XCTAssertEqual(CodexQuestionReply.id(item: "call_1", index: 0), #"["request_user_input_async","call_1",0]"#)
        let one = CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "Run $deploy as @ops?\nNow / later", answer: "Use $other \"now\"/é\n2")])
        XCTAssertEqual(one, "<send_user_message_question_reply>\n" + #"[{"answer":"Use $other \"now\"/é\n2","question":"Run \u0024deploy as \u0040ops? Now / later","questionItemId":"[\"request_user_input_async\",\"call_1\",0]"}]"# + "\n</send_user_message_question_reply>")
        XCTAssertEqual(CodexQuestionReply.shown(one), "> Run $deploy as @ops? Now / later\n\nUse $other \"now\"/é\n2")
        // The question is cut to 512 bytes, between characters.
        let long = try XCTUnwrap(CodexQuestionReply.parse(CodexQuestionReply.message([.init(id: "a", question: "x" + String(repeating: "é", count: 400), answer: "y")])))
        XCTAssertEqual(long[0].question, "x" + String(repeating: "é", count: 255))
        // Too long an ID leaves plain words.
        let id = String(repeating: "i", count: 513)
        XCTAssertEqual(CodexQuestionReply.message([.init(id: id, question: "Which?", answer: "This")]), "> Which?\n\nThis")
        XCTAssertEqual(CodexQuestionReply.message([.init(id: id, question: "Run $deploy?\n" + String(repeating: "x", count: 600), answer: "This")]), "> Re: Run $deploy? " + String(repeating: "x", count: 499) + "\n\nThis")
    }
    func testRepliesAreReadAsCodexReadsThem() {
        let row = #"{"questionItemId":"one","question":"First?","answer":"Yes","extra":true}"#, two = #"{"questionItemId":"two","question":"Second?","answer":"No"}"#
        func wrapped(_ body: String) -> String { " \n<send_user_message_question_reply>\n\(body)\n</send_user_message_question_reply>\n " }
        XCTAssertEqual(CodexQuestionReply.parse(wrapped(row)), [.init(id: "one", question: "First?", answer: "Yes")])
        XCTAssertEqual(CodexQuestionReply.shown(wrapped("[\(row),\(two)]")), "> First?\n\nYes\n\n> Second?\n\nNo")
        for text in ["> First?\n\nYes", wrapped("[]"), wrapped("[\(row),null]"), "Quoted: " + wrapped(row), wrapped(row) + "trailing", "<send_user_message_question_reply>", ""] {
            XCTAssertNil(CodexQuestionReply.parse(text), text); XCTAssertEqual(CodexQuestionReply.shown(text), text)
        }
    }

    /// Codex's editor extension puts its own context first.
    func testAReplyFromTheEditorExtensionIsRead() {
        let reply = CodexQuestionReply.message([.init(id: "one", question: "First?", answer: "Yes")])
        XCTAssertEqual(CodexQuestionReply.shown("# Context from my IDE setup:\n\n## Active file: a.swift\n\n## My request for Codex:\n" + reply), "> First?\n\nYes")
        XCTAssertNil(CodexQuestionReply.parse("# Context from my IDE setup:\n\n" + reply))
    }
    /// The terminal's recovered draft: a long question is cut and marked, and there's an answer under it.
    func testOnlyAnAnsweredQuoteCounts() {
        let long = String(repeating: "q", count: 600)
        XCTAssertTrue(CodexQuestionReply.quotes("> " + String(repeating: "q", count: 512) + "…\n\nYes", long))
        XCTAssertTrue(CodexQuestionReply.quotes("> Re: Ask @sam?\n> Now?\n\nYes", "Ask @sam?\nNow?"))
        XCTAssertTrue(CodexQuestionReply.quotes("> Which?\n>\n> Now?\n\nYes", "Which?\r\n\r\nNow?\n"))
        for text in ["> Which?\n", "> Which?\n\n \n", "What does this mean?\n> Which?\nIt's unclear", "Which?\n\nThis"] { XCTAssertFalse(CodexQuestionReply.quotes(text, "Which?"), text) }
    }

    // MARK: The card

    @MainActor func testTheCardShowsEveryQuestionAndTheAgentWorksOn() async throws {
        let (c, _, _) = try await workspace(); defer { c.client.disconnect() }
        ask(c, Self.item("call_1", [["title": "Which branch?", "options": ["main", "next"]], ["title": "Who reviews it?", "options": NSNull()]]))
        XCTAssertEqual(c.attention.count, 1)
        let request = c.attention[0], card = try XCTUnwrap(request.card)
        XCTAssertEqual(card.title, "2 questions"); XCTAssertEqual(card.questions.map(\.text), ["Which branch?", "Who reviews it?"])
        XCTAssertEqual(card.questions.map { $0.choices.map(\.label) }, [["main", "next"], []]); XCTAssertEqual(card.options.map(\.label), ["Dismiss"])
        XCTAssertTrue(request.isAnsweredInCard); XCTAssertFalse(request.holdsAgent); XCTAssertEqual(request.title, "Question")
        // It's in Needs you and Inbox, and the agent still counts as working.
        let goal = c.state.goals![0]
        XCTAssertEqual(c.view.needsYouCount(goal), 1); XCTAssertEqual(c.view.goalInputSessions(goal).map(\.title), ["Worker"])
        XCTAssertTrue(c.view.hasNeedsYouItems())
        XCTAssertEqual(c.view.phase(of: worker(c)), .running); XCTAssertEqual(c.view.goalWork(goal).map(\.title), ["Worker"])
        XCTAssertTrue(c.view.goalTurnsAwaitingAnswer(goal).isEmpty)
        // Its lead hears of it once.
        let updates = (c.state.supervisorUpdates ?? []).filter { $0.sourceID == worker(c).id }
        XCTAssertEqual(updates.map(\.detail), ["It goes on without waiting for the answer: Which branch?\nWho reviews it?"]); XCTAssertEqual(updates.map(\.kind), ["Asked the user"])
        // The iPhone gets the same card.
        let wire = HostService.wire(card, request: request, agentName: "Worker", workspace: "")
        XCTAssertEqual(wire.questions?.map(\.id), ["0", "1"]); XCTAssertEqual(wire.options.map(\.id), ["dismiss"]); XCTAssertFalse(wire.isPlain)
        // Its turn ends: the question stays, and now it's what the agent has to show.
        c.client.onNotification?("turn/completed", ["threadId": "worker", "turn": ["id": "t1", "status": "completed", "items": [["type": "agentMessage", "text": "Done"]]]])
        XCTAssertEqual(c.attention.map(\.id), [request.id]); XCTAssertEqual(c.view.phase(of: worker(c)), .needsYou)
        XCTAssertEqual(c.view.requestTitle(worker(c).id), "Question")
    }
    /// An ordinary agent message, and one it sends the user mid-turn without a question, ask nothing.
    @MainActor func testOnlyQuestionsMakeACard() async throws {
        let (c, _, _) = try await workspace(connected: false)
        ask(c, ["type": "agentMessage", "id": "a", "text": "Hi", "phase": "final_answer"])
        ask(c, ["type": "agentMessage", "id": "b", "text": "Hi", "delivery": "async", "questions": NSNull()])
        ask(c, ["type": "agentMessage", "id": "c", "text": "Hi", "delivery": "async", "questions": [] as [Object]])
        ask(c, thread: "a subagent's")
        XCTAssertTrue(c.attention.isEmpty); XCTAssertNil(worker(c).askedQuestions)
    }

    // MARK: Answering

    @MainActor func testTheAnswerSteersARunningTurnAndStartsOneWhenIdle() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        ask(c)
        try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["next"]]]])
        XCTAssertTrue(c.attention.isEmpty); XCTAssertEqual(worker(c).askedQuestions?.map { $0.questions[0].outcome }, [.answered])
        let steer = try XCTUnwrap(server.sent("turn/steer").first)
        XCTAssertEqual(string(steer["expectedTurnId"]), "t1"); XCTAssertEqual(Set(steer.keys), ["threadId", "expectedTurnId", "input"], "Nothing of ymux's goes with it")
        XCTAssertEqual(CodexQuestionReply.parse(server.texts()[0]), [.init(id: #"["request_user_input_async","call_1",0]"#, question: "Which branch?", answer: "next")])
        // The agent's instruction reads as the user would write it, also after Codex repeats the message.
        let revision = worker(c).revision
        XCTAssertEqual(worker(c).intent, "> Which branch?\n\nnext")
        says(c, server.texts()[0]); XCTAssertEqual(worker(c).revision, revision)
        XCTAssertTrue((c.state.supervisorUpdates ?? []).filter { $0.kind == Coordinator.askedUpdate }.isEmpty)

        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        ask(c, Self.item("call_2"))
        try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["In my own words"]]]])
        XCTAssertEqual(server.sent("turn/start").count, 1); XCTAssertTrue(c.attention.isEmpty)
        XCTAssertEqual(CodexQuestionReply.parse(server.texts()[1])?.map(\.answer), ["In my own words"])
    }
    /// The turn ended as the answer went out: the answer starts the next one.
    @MainActor func testAnAnswerThatMissesTheTurnStartsAnother() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        server.refuse = { method, _ in method == "turn/steer" ? "no active turn to steer" : nil }
        ask(c)
        let sending = Task { try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["main"]]]]) }
        for _ in 0..<200 where server.sent("turn/steer").isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        c.client.onNotification?("turn/completed", ["threadId": "worker", "turn": ["id": "t1", "status": "completed", "items": [] as [Object]]])
        try await sending.value
        XCTAssertEqual(server.sent("turn/steer").count, 1); XCTAssertEqual(server.sent("turn/start").count, 1); XCTAssertTrue(c.attention.isEmpty)
    }
    /// While an answer waits for its next try, another client answers, or the agent starts a new conversation.
    @MainActor func testAnAnswerThatCameTooLateIsNotSentAgain() async throws {
        for change in ["answered", "cleared"] {
            let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
            server.refuse = { method, _ in method == "turn/steer" ? "no active turn to steer" : nil }
            ask(c)
            let request = c.attention[0]
            let sending = Task { try await c.answer(request, response: ["answers": ["0": ["answers": ["main"]]]]) }
            for _ in 0..<200 where server.sent("turn/steer").isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
            do { try await c.answer(request, response: ["decision": "dismiss"]); XCTFail("It's being sent") } catch { XCTAssertEqual(error.localizedDescription, "This answer is already on its way") }
            if change == "answered" { says(c, CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "Which branch?", answer: "next")])) }
            else { c.state.sessions[1].threadID = "cleared"; c.saveUI() }
            c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
            do { try await sending.value; XCTFail("It wasn't sent") } catch { XCTAssertEqual(error.localizedDescription, "This question is no longer open", change) }
            XCTAssertTrue(server.sent("turn/start").isEmpty, change)
        }
    }
    /// Codex took the message and the connection went before it said so. Only that very message shows that it arrived.
    @MainActor func testAnUnconfirmedAnswerCountsOnceItShowsUp() async throws {
        for arrives in [true, false] {
            let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
            server.silent = ["turn/steer"]
            ask(c)
            let sending = Task { try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["main"]]]]) }
            for _ in 0..<200 where server.texts().isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
            says(c, arrives ? server.texts()[0] : CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "Which branch?", answer: "next")]))
            c.client.disconnect()
            do { try await sending.value; XCTAssertTrue(arrives) } catch { XCTAssertFalse(arrives); XCTAssertTrue(error is SessionPromptUnconfirmed) }
            XCTAssertTrue(c.attention.isEmpty)
        }
    }
    /// Another Mac or an iPhone repeats a request it got no reply to, with the same ID.
    @MainActor func testARepeatedRequestSendsTheAnswerOnce() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        server.silent = ["turn/steer"]
        ask(c)
        let feed = HostService(model: c, hostName: "h", ymuxVersion: "t").workspaceFeed, id = c.attention[0].id
        let answer = HostAPI.AttentionAnswer(attentionID: id, response: HostAPI.JSONValue(any: ["answers": ["0": ["answers": ["main"]]]] as Object), requestID: UUID().uuidString)
        let first = Task { try await feed.answer(answer) }
        for _ in 0..<200 where server.texts().isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let second = Task { try await feed.answer(answer) }
        try await Task.sleep(nanoseconds: 20_000_000)
        c.client.disconnect()
        for task in [first, second] { do { _ = try await task.value; XCTFail("Unconfirmed") } catch { XCTAssertTrue(error is SessionPromptUnconfirmed) } }
        do { _ = try await feed.answer(answer); XCTFail("Still unconfirmed") } catch { XCTAssertTrue(error is SessionPromptUnconfirmed) }
        XCTAssertEqual(server.texts().count, 1)
    }
    @MainActor func testAFailedAnswerKeepsTheCard() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        server.refuse = { method, _ in method == "turn/start" ? "thread is archived" : nil }
        ask(c)
        let request = c.attention[0]
        do { try await c.answer(request, response: ["answers": ["0": ["answers": ["main"]]]]); XCTFail("It wasn't taken") } catch { XCTAssertTrue(error.localizedDescription.contains("archived")) }
        do { try await c.answer(request, response: ["answers": [:] as Object]); XCTFail("No answer") } catch { XCTAssertEqual(error.localizedDescription, "Type an answer") }
        XCTAssertEqual(c.attention.map(\.id), [request.id])
        server.refuse = { _, _ in nil }
        try await c.answer(request, response: ["answers": ["0": ["answers": ["main"]]]])
        do { try await c.answer(request, response: ["answers": ["0": ["answers": ["next"]]]]); XCTFail("Answered twice") } catch { XCTAssertEqual(error.localizedDescription, "This question is no longer open") }
        XCTAssertEqual(server.texts().count, 2)
    }
    @MainActor func testDismissTellsTheAgentNothing() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        ask(c)
        let request = c.attention[0], item = InboxItem(kind: .attention(sessionID: request.sessionID, attentionID: request.id), date: Date())
        try await c.answer(request, response: request.card!.options[0].response)
        XCTAssertTrue(c.attention.isEmpty); XCTAssertTrue(server.texts().isEmpty)
        XCTAssertEqual(c.view.inboxOutcome(item, baseline: nil), .dismissed)
        c.state.sessions[1].askedQuestions = nil; XCTAssertEqual(c.view.inboxOutcome(item, baseline: nil), .closed, "A remote host doesn't say how it ended")
        ask(c); try await c.answer(c.attention[0], response: request.card!.options[0].response)
        // Codex shows the item again, for example when the turn is read again: it stays closed.
        ask(c); XCTAssertTrue(c.attention.isEmpty)
    }

    // MARK: Answered somewhere else

    @MainActor func testAnswersInCodexsTerminalCloseThemOneByOne() async throws {
        let (c, _, _) = try await workspace(connected: false)
        ask(c, Self.item("call_1", [["title": "Which branch?", "options": ["main"]], ["title": "Who reviews it?"]]))
        let id = c.attention[0].id
        says(c, "Something else entirely"); XCTAssertEqual(c.attention[0].card?.questions.count, 2)
        says(c, CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "Which branch?", answer: "main")]))
        XCTAssertEqual(c.attention.map(\.id), [id]); XCTAssertEqual(c.attention[0].card?.questions.map(\.text), ["Who reviews it?"]); XCTAssertEqual(c.attention[0].card?.questions.map(\.id), ["1"])
        // What the terminal puts in the prompt box when the turn ends first: the question, quoted, above the answer.
        says(c, "By the way\n\n> Who reviews it?\n\nSam")
        XCTAssertTrue(c.attention.isEmpty)
        // An older desktop app names the item.
        ask(c, Self.item("call_2", [["title": "A?"], ["title": "B?"]]))
        says(c, #"<send_user_message_question_reply>{"questionItemId":"call_2","question":"A?","answer":"x"}</send_user_message_question_reply>"#)
        XCTAssertTrue(c.attention.isEmpty)
        XCTAssertEqual(worker(c).intent, "> A?\n\nx")
    }
    /// The goal manager's page gets the user's answer in words, and not the question as the manager's reply.
    @MainActor func testTheGoalManagersDiscussionShowsTheAnswer() async throws {
        let (c, _, dir) = try await workspace(); defer { c.client.disconnect() }
        var front = Session(projectID: dir.path, title: "Goal manager", workspace: dir.path, manager: true)
        front.threadID = "front"; front.activity = "Running"; front.activeTurn = "t1"
        c.state.sessions.append(front)
        XCTAssertEqual(c.topManager?.id, front.id)
        c.client.onNotification?("item/completed", ["threadId": "front", "turnId": "t1", "item": ["type": "agentMessage", "id": "m", "text": "Made the goal."]])
        ask(c, thread: "front")
        try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["main"]]]])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["> Which branch?\n\nmain"]); XCTAssertEqual(c.managerDiscussion.last?.author, "You")
        c.client.onNotification?("turn/completed", ["threadId": "front", "turn": ["id": "t1", "status": "completed", "items": [] as [Object]]])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["> Which branch?\n\nmain", "Made the goal."])
    }

    // MARK: How long it stays

    /// Nothing ymux does with an idle agent waits for the answer.
    @MainActor func testAnOpenQuestionHoldsNothingUp() async throws {
        let (c, _, _) = try await workspace(); defer { c.client.disconnect() }
        for i in 0...1 { c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle" }
        ask(c); ask(c, thread: "lead", Self.item("call_2"))
        let lead = c.state.sessions[0]
        XCTAssertEqual(c.attention.count, 2)
        XCTAssertFalse(c.isHeldUp(lead.id)); XCTAssertTrue(c.goalOwnerHasSettled(lead)); XCTAssertNil(c.idleMailHold(lead.id))
        XCTAssertTrue(c.canArchiveSettledSession(worker(c))); XCTAssertEqual(c.agentsRunning(finishing: c.state.goals![0].id).map(\.title), [])
        // Retired by its lead: it asks nothing more, also when it's reused.
        try c.retireWorker(worker(c).id, expectedRevision: worker(c).revision)
        XCTAssertEqual(c.attention.map(\.sessionID), [lead.id]); XCTAssertNil(worker(c).askedQuestions)
        // The goal is done, then open again.
        c.state.goals?[0].status = "done"; c.saveUI(); XCTAssertTrue(c.attention.isEmpty)
        c.state.goals?[0].status = "active"; c.saveUI(); XCTAssertEqual(c.attention.map(\.sessionID), [lead.id])
        // Another conversation took this one's place.
        c.state.sessions[0].threadID = "cleared"; c.saveUI(); XCTAssertTrue(c.attention.isEmpty)
    }
    /// A request that holds the agent up goes with the connection it came on; a question stays.
    @MainActor func testQuestionsOutliveTheConnectionAndYmux() async throws {
        let (c, _, dir) = try await workspace()
        ask(c); c.attention.append(Attention(id: "codex:x", wireID: 3, method: "item/commandExecution/requestApproval", params: ["command": "ls"], sessionID: worker(c).id, generation: 0))
        XCTAssertEqual(c.view.requestTitle(worker(c).id), "Approval needed"); XCTAssertEqual(c.view.phase(of: worker(c)), .needsYou)
        let asked = c.attention[0]
        c.client.disconnect(); c.client.onDisconnect?("gone")
        XCTAssertEqual(c.attention.map(\.id), [asked.id])
        do { try await c.answer(asked, response: ["answers": ["0": ["answers": ["main"]]]]); XCTFail("Not connected") } catch { XCTAssertTrue(error.localizedDescription.contains("isn't connected to Codex"), error.localizedDescription) }
        for i in c.state.sessions.indices { c.state.sessions[i].toolCatalogVersion = SnapshotFormat.catalogVersion }
        c.state.goals![0].workState = "agent"; c.state.goals![0].requiresHumanCompletion = true; c.state.goals![0].ledgerEntries = []; c.state.goals![0].ledgerDirectory = dir.path
        if c.state.supervisorUpdates == nil { c.state.supervisorUpdates = [] }
        try c.persist(); c.flushSaves()
        // The next launch of ymux; this one still holds its folder.
        let next = dir.appendingPathExtension("next"); defer { try? FileManager.default.removeItem(at: next) }
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasPrefix("ymux.sqlite") { try FileManager.default.copyItem(at: dir.appendingPathComponent(file), to: next.appendingPathComponent(file)) }
        let again = try Coordinator(directory: next)
        XCTAssertEqual(again.attention.map(\.id), [asked.id]); XCTAssertEqual(again.attention[0].receivedAt.timeIntervalSince(asked.receivedAt), 0, accuracy: 0.01)
        XCTAssertEqual(again.attention[0].card?.questions.map(\.text), ["Which branch?"])
    }
    /// ymux was closed while an agent asked, and while another client answered.
    @MainActor func testQuestionsFromWhileYmuxWasAwayAreFound() async throws {
        let (c, _, _) = try await workspace(connected: false)
        let history = HistoryCodex(limit: 1 << 20)
        func turn(_ id: String, _ items: [Object]) -> Object { ["id": id, "status": "completed", "items": items] }
        let reply = CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "answered", index: 0), question: "Old?", answer: "Yes")])
        let noise: [Object] = (0..<120).map { ["type": "commandExecution", "id": "x\($0)", "aggregatedOutput": "…"] }
        history.add(thread: "worker", turns: [
            turn("t0", [Self.item("reported", [["title": "Seen before?"]])]),
            turn("t1", [Self.item("answered", [["title": "Old?"]]), ["type": "userMessage", "id": "u", "content": [["type": "text", "text": reply]]]] + noise),
            turn("t2", [Self.item("open", [["title": "Still open?"]]), ["type": "agentMessage", "id": "m", "text": "Done"]])])
        c.client.openSocket = { _ in history.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test"); defer { c.client.disconnect() }
        c.state.sessions[1].reportedTurnID = "t0"
        try await c.refresh(worker(c).id)
        for _ in 0..<200 where c.attention.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(c.attention.compactMap { $0.card?.questions.map(\.text) }, [["Still open?"]])
        XCTAssertEqual(worker(c).askedQuestions?.map(\.itemID), ["answered", "open"]); XCTAssertEqual(worker(c).askedQuestions?.first?.isOpen, false)
        XCTAssertEqual(worker(c).askedProgress, AskedProgress(threadID: "worker", turnID: "t2", complete: true))
        // Read once per connection.
        let reads = history.methods("thread/items/list").count
        try await c.refresh(worker(c).id); try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(history.methods("thread/items/list").count, reads)
    }
    /// The connection goes again while ymux reads what it missed; an answer comes before the question has been read.
    @MainActor func testWhatWasMissedIsStillReadAfterAnotherDisconnect() async throws {
        let (c, _, _) = try await workspace(connected: false)
        let history = HistoryCodex(limit: 1 << 20); history.closesOnItems = true
        func turn(_ id: String, _ items: [Object]) -> Object { ["id": id, "status": "completed", "items": items] }
        history.add(thread: "worker", turns: [turn("t0", [["type": "agentMessage", "id": "m0", "text": "Hi"]]), turn("t1", [Self.item("a", [["title": "First?"]]), Self.item("b", [["title": "Second?"]]), ["type": "agentMessage", "id": "m", "text": "Done"]])])
        c.client.openSocket = { _ in history.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test"); defer { c.client.disconnect() }
        c.state.sessions[1].reportedTurnID = "t0"
        try await c.refresh(worker(c).id)
        for _ in 0..<200 where c.client.connected { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(worker(c).reportedTurnID, "t1"); XCTAssertEqual(worker(c).askedProgress?.turnID, "t0"); XCTAssertTrue(c.attention.isEmpty)

        // A turn that runs from start to end while that's still read doesn't move the mark past it.
        history.closesOnItems = false
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test")
        c.client.onNotification?("turn/started", ["threadId": "worker", "turn": ["id": "t2"]])
        XCTAssertEqual(c.askedCatchUp(worker(c).id)?.state, .reading); XCTAssertTrue(c.mayHaveAskedMore(worker(c)))
        says(c, CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "a", index: 0), question: "First?", answer: "Yes")]))
        c.client.onNotification?("turn/completed", ["threadId": "worker", "turn": ["id": "t2", "status": "completed", "items": [] as [Object]]])
        XCTAssertEqual(worker(c).reportedTurnID, "t2"); XCTAssertEqual(worker(c).askedProgress?.turnID, "t0")
        try await caughtUp(c)
        XCTAssertEqual(c.attention.compactMap { $0.card?.questions.map(\.text) }, [["Second?"]]); XCTAssertFalse(c.mayHaveAskedMore(worker(c)))
        XCTAssertEqual(worker(c).askedProgress, AskedProgress(threadID: "worker", turnID: "t2", complete: true))
        XCTAssertEqual((c.state.supervisorUpdates ?? []).filter { $0.kind == Coordinator.askedUpdate }.map(\.detail), ["It goes on without waiting for the answer: Second?"])
    }
    @MainActor private func caughtUp(_ c: Coordinator) async throws {
        for _ in 0..<400 where c.askedCatchUp(worker(c).id)?.state == .reading { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(c.askedCatchUp(worker(c).id)?.state, .done)
    }
    /// Codex's own trouble, such as a failed read of its storage, isn't an answer; a method it doesn't have is.
    func testWhichRefusalsMayPass() {
        XCTAssertEqual([-32603, -32601, -32600].map { (CodexRPCError.decode(["code": $0, "message": "x"] as Object) as? CodexRefused)?.mayPass }, [true, false, false])
    }
    /// The user answers before ymux has read that another client did.
    @MainActor func testAnAnswerWaitsUntilWhatWasMissedIsRead() async throws {
        let (c, _, _) = try await workspace(connected: false)
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        c.state.sessions[1].askedProgress = AskedProgress(threadID: "worker", turnID: "t0", complete: true)
        ask(c)
        let history = HistoryCodex(limit: 1 << 20), reply = CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "Which branch?", answer: "next")])
        history.add(thread: "worker", turns: [["id": "t0", "status": "completed", "items": [] as [Object]], ["id": "t1", "status": "completed", "items": [["type": "userMessage", "id": "u", "content": [["type": "text", "text": reply]]]] as [Object]]])
        c.client.openSocket = { _ in history.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test"); defer { c.client.disconnect() }
        do { try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["main"]]]]); XCTFail("It has an answer") } catch { XCTAssertEqual(error.localizedDescription, "This question is no longer open") }
        XCTAssertEqual(history.methods("turn/"), []); XCTAssertTrue(c.attention.isEmpty)
    }
    /// What ymux couldn't read may hold the answer already, so nothing is sent until it can.
    @MainActor func testNothingIsSentWhileWhatWasMissedCannotBeRead() async throws {
        let (c, _, _) = try await workspace(connected: false)
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"; c.askedCatchUpPause = 1_000_000
        c.state.sessions[1].askedProgress = AskedProgress(threadID: "worker", turnID: "t0", complete: true)
        ask(c); ask(c, Self.item("call_2", [["title": "Another?"]]))
        let history = HistoryCodex(limit: 1 << 20); history.failsOnItems = true
        history.add(thread: "worker", turns: [["id": "t0", "status": "completed", "items": [] as [Object]], ["id": "t1", "status": "completed", "items": [["type": "agentMessage", "id": "m", "text": "Done"]] as [Object]]])
        c.client.openSocket = { _ in history.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test"); defer { c.client.disconnect() }
        let first = c.attention[0], answer: Object = ["answers": ["0": ["answers": ["main"]]]]
        do { try await c.answer(first, response: answer); XCTFail("It can have an answer") } catch { XCTAssertTrue(error.localizedDescription.contains("couldn’t read"), error.localizedDescription) }
        XCTAssertEqual(c.askedCatchUp(worker(c).id)?.state, .failed); XCTAssertTrue(c.mayHaveAskedMore(worker(c)))
        XCTAssertEqual(history.methods("turn/"), []); XCTAssertEqual(worker(c).askedProgress?.turnID, "t0")
        // Dismissing tells nobody anything, so it needs none of that.
        try await c.answer(c.attention[1], response: ["decision": "dismiss"]); XCTAssertEqual(c.attention.map(\.id), [first.id])
        history.failsOnItems = false
        try await c.answer(first, response: answer)
        XCTAssertEqual(history.methods("turn/"), ["turn/start"]); XCTAssertTrue(c.attention.isEmpty); XCTAssertFalse(c.mayHaveAskedMore(worker(c)))
    }
    /// ymux stops following a conversation, another client answers, and it's opened again on the same connection.
    @MainActor func testAConversationOpenedAgainIsReadAgain() async throws {
        let (c, _, _) = try await workspace(connected: false)
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"; c.state.sessions[1].reportedTurnID = "t0"
        let history = HistoryCodex(limit: 1 << 20)
        let asked: Object = ["id": "t0", "status": "completed", "items": [Self.item()]]
        let reply = CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "Which branch?", answer: "next")])
        history.add(thread: "worker", turns: [asked])
        c.client.openSocket = { _ in history.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test"); defer { c.client.disconnect() }
        ask(c); try await caughtUp(c); XCTAssertEqual(c.attention.count, 1)
        // As a finished goal's agent: ymux lets go of the conversation, and an answer first follows it again.
        c.unloadThread(of: worker(c)); XCTAssertNil(c.askedCatchUp(worker(c).id)); XCTAssertTrue(c.deferredThreads.contains(worker(c).id))
        history.add(thread: "worker", turns: [asked, ["id": "t1", "status": "completed", "items": [["type": "userMessage", "id": "u", "content": [["type": "text", "text": reply]]]] as [Object]]])
        do { try await c.answer(c.attention[0], response: ["answers": ["0": ["answers": ["main"]]]]); XCTFail("It has an answer") } catch { XCTAssertEqual(error.localizedDescription, "This question is no longer open") }
        XCTAssertFalse(c.deferredThreads.contains(worker(c).id)); XCTAssertEqual(history.methods("turn/"), []); XCTAssertTrue(c.attention.isEmpty)
        // A reading that began before the conversation was left has no say in the next one.
        c.endAskedCatchUp(thread: "worker"); c.startAskedCatchUp(worker(c).id); let old = c.askedCatchUp(worker(c).id)?.id
        c.endAskedCatchUp(thread: "worker"); c.startAskedCatchUp(worker(c).id); XCTAssertNotEqual(c.askedCatchUp(worker(c).id)?.id, old)
        try await caughtUp(c)
    }
    /// The connection went before ymux heard that the agent's first turn had started.
    @MainActor func testTheFirstTurnIsReadWithoutAMark() async throws {
        let (c, _, _) = try await workspace(connected: false)
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        let history = HistoryCodex(limit: 1 << 20)
        history.add(thread: "worker", turns: [["id": "t1", "status": "completed", "items": [Self.item(), ["type": "agentMessage", "id": "m", "text": "Done"]] as [Object]]])
        c.client.openSocket = { _ in history.open() }
        try await c.client.connect(endpoint: "ws://127.0.0.1:1/asked", token: "test"); defer { c.client.disconnect() }
        try await c.refresh(worker(c).id); try await caughtUp(c)
        XCTAssertEqual(c.attention.count, 1); XCTAssertEqual(worker(c).askedProgress, AskedProgress(threadID: "worker", turnID: "t1", complete: true))
        // Archived, it asks nothing more, whatever is still being read; used again, it starts with nothing open.
        c.state.sessions[1].reportedTurnID = nil; c.state.sessions[1].askedProgress = nil; c.state.sessions[1].askedQuestions = nil
        c.endAskedCatchUp(thread: "worker"); c.restoresInFlight = [worker(c).id]; c.startAskedCatchUp(worker(c).id); c.restoresInFlight = []
        XCTAssertEqual(c.askedCatchUp(worker(c).id)?.state, .reading)
        c.state.sessions[1].archived = true
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(worker(c).askedQuestions)
    }
    /// The user finishes the goal while the answer waits.
    @MainActor func testAnAnswerForAFinishedGoalIsNotSent() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        ask(c); try await caughtUp(c)
        let request = c.attention[0]
        c.restoringSessionIDs = [worker(c).id]
        let sending = Task { try await c.answer(request, response: ["answers": ["0": ["answers": ["main"]]]]) }
        try await Task.sleep(nanoseconds: 60_000_000)
        c.state.goals![0].status = "done"; try c.persist(); XCTAssertTrue(c.attention.isEmpty)
        c.restoringSessionIDs = []
        do { try await sending.value; XCTFail("Nobody asks any more") } catch { XCTAssertEqual(error.localizedDescription, "This question is no longer open") }
        XCTAssertEqual(server.texts(), [])
    }
    /// While an answer is on its way, nothing replaces the conversation or takes the agent elsewhere.
    @MainActor func testAnAnswerOnItsWayKeepsTheAgentInPlace() async throws {
        let (c, server, _) = try await workspace(); defer { c.client.disconnect() }
        server.silent = ["turn/start"]
        c.state.sessions[1].activeTurn = nil; c.state.sessions[1].activity = "Idle"
        ask(c)
        let request = c.attention[0], sending = Task { try await c.answer(request, response: ["answers": ["0": ["answers": ["main"]]]]) }
        for _ in 0..<200 where server.texts().isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(c.moveWaits([worker(c)], interrupt: false).count, 1); XCTAssertFalse(c.goalOwnerHasSettled(worker(c)))
        do { _ = try await c.replaceTerminalThread(worker(c).id, method: "thread/start", params: [:]); XCTFail("It's busy") } catch {}
        do { _ = try await c.promptSession(worker(c).id, text: "Something else"); XCTFail("It's busy") } catch { XCTAssertTrue(error.localizedDescription.contains("send it in a moment"), error.localizedDescription) }
        c.client.disconnect(); _ = try? await sending.value
        XCTAssertFalse(c.inFlight.contains(worker(c).id)); XCTAssertEqual(c.attention.map(\.id), [request.id])
        // The other way round, too.
        c.inFlight.insert(worker(c).id)
        do { try await c.answer(request, response: ["decision": "dismiss"]); XCTFail("It's busy") } catch { XCTAssertTrue(error.localizedDescription.contains("try again in a moment")) }
    }
    /// The lead's record of a question and of an approval are apart, and each goes when that's over.
    @MainActor func testTheLeadsRecordsFollowWhatIsOpen() async throws {
        let (c, _, _) = try await workspace(connected: false)
        func pending() -> [String] { (c.state.supervisorUpdates ?? []).filter { $0.sourceID == worker(c).id }.map(\.kind) }
        ask(c, Self.item("call_1", [["title": "A?"]])); ask(c, Self.item("call_2", [["title": "B?"]]))
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.detail), ["It goes on without waiting for the answer: A?\nB?"])
        await c.client.onRequest?(7, "item/commandExecution/requestApproval", ["threadId": "worker", "turnId": "t1", "command": "ls"])
        XCTAssertEqual(pending(), ["Asked the user", "Needs human input"]); XCTAssertTrue(c.isHeldUp(worker(c).id))
        c.client.onNotification?("serverRequest/resolved", ["threadId": "worker", "requestId": 7])
        XCTAssertEqual(pending(), ["Asked the user"]); XCTAssertFalse(c.isHeldUp(worker(c).id))
        says(c, CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "A?", answer: "x")]))
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.detail), ["It goes on without waiting for the answer: B?"])
        try await c.answer(c.attention[0], response: ["decision": "dismiss"]); XCTAssertEqual(pending(), [])
        // The conversation that asked is replaced.
        ask(c, Self.item("call_3")); XCTAssertEqual(pending(), ["Asked the user"]); XCTAssertFalse(c.pruneUnreadableInbox())
        c.state.sessions[1].threadID = "cleared"; XCTAssertTrue(c.pruneUnreadableInbox()); XCTAssertEqual(pending(), [])
    }
    /// A view of the card is drawn again when one of its questions is answered; a past conversation brings its own back.
    @MainActor func testACardChangesWithItsQuestions() async throws {
        let (c, _, _) = try await workspace(connected: false)
        ask(c, Self.item("call_1", [["title": "A?"], ["title": "B?"]]))
        let before = c.attention, saved = worker(c)
        says(c, CodexQuestionReply.message([.init(id: CodexQuestionReply.id(item: "call_1", index: 0), question: "A?", answer: "x")]))
        XCTAssertEqual(before.map(\.id), c.attention.map(\.id)); XCTAssertFalse(Attention.same(before, c.attention)); XCTAssertTrue(Attention.same(c.attention, c.attention))
        var other = Session(projectID: "p", title: "Other", workspace: "/tmp"); other.take(saved, choice: ModelChoice(provider: .codex, model: "m", effort: "low"))
        XCTAssertTrue(other.hasOpenAskedQuestions); other.threadID = "another"; XCTAssertFalse(other.hasOpenAskedQuestions)
    }
    func testOnlyALimitedNumberIsRemembered() async throws {
        try await MainActor.run {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-asked-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: dir) }
            let c = try Coordinator(directory: dir); var s = Session(projectID: "p", title: "Worker", workspace: "/tmp"); s.threadID = "worker"; c.state.sessions = [s]
            _ = c.noteAskedQuestions(s.id, item: Self.item("first"))
            for n in 0..<Coordinator.rememberedAskedQuestions { _ = c.noteAskedQuestions(s.id, item: Self.item("c\(n)")); c.closeAskedQuestions(s.id, as: .dismissed) { asked, _ in asked.itemID != "first" } }
            XCTAssertEqual(c.state.sessions[0].askedQuestions?.count, Coordinator.rememberedAskedQuestions)
            XCTAssertEqual(c.attention.map(\.id), ["codex-asked:\(s.id):first"], "An open one is never the one forgotten")
        }
    }
}
