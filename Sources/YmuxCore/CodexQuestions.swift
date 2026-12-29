import Foundation

/// Questions a Codex agent asks without waiting for the answer (`request_user_input_async`). Codex makes no request of
/// them: they come as an agent message with `questions`, the turn goes on, and an answer is an ordinary user message in a
/// fixed form (`CodexQuestionReply`), from any client. So ymux keeps them on the session itself, through the end of the
/// turn, a reconnect and a restart, until they're answered or dismissed. Its card is an `Attention` that doesn't hold
/// the agent up (`Attention.holdsAgent`).
public struct AskedQuestions: Codable, Equatable {
    public enum Outcome: String, Codable { case answered, dismissed }
    public struct Question: Codable, Equatable {
        public var title: String
        public var options: [String]
        /// nil while it's open. Another client can answer them one at a time.
        public var outcome: Outcome?
    }
    public var itemID: String
    public var threadID: String
    public var questions: [Question]
    public var askedAt: Date

    public var isOpen: Bool { questions.contains { $0.outcome == nil } }

    /// Whether a Codex item asks something, rather than being one of the agent's replies.
    static func isAsked(_ item: Object) -> Bool {
        string(item["type"]) == "agentMessage" && string(item["delivery"]) == "async" && (item["questions"] as? [Object])?.isEmpty == false
    }
    init?(item: Object, threadID: String, now: Date = Date()) {
        guard Self.isAsked(item), !string(item["id"]).isEmpty else { return nil }
        itemID = string(item["id"]); self.threadID = threadID; askedAt = now
        questions = (item["questions"] as? [Object] ?? []).map { Question(title: string($0["title"]), options: $0["options"] as? [String] ?? []) }
    }
    /// What the card is made of: the open questions, by their place in the item.
    var params: Object {
        ["itemId": itemID, "threadId": threadID, "questions": questions.enumerated().filter { $0.element.outcome == nil }.map { index, question in
            ["id": String(index), "question": question.title, "options": question.options.map { ["label": $0] }] as Object
        }]
    }
}

/// The user message that answers such questions, as Codex's own terminal and desktop app write and read it
/// (`AnsweredQuestion` in Codex's `context-fragments`).
enum CodexQuestionReply {
    struct Entry: Equatable { var id: String, question: String, answer: String }
    static let opening = "<send_user_message_question_reply>", closing = "</send_user_message_question_reply>"
    /// Codex's limits, in bytes, for the question it repeats and for an ID in this form.
    static let limit = 512

    /// `JSON.stringify([tool, item, index])`, which every client uses as the question's ID.
    static func id(item: String, index: Int) -> String { "[\"request_user_input_async\",\(json(item)),\(index)]" }

    static func message(_ entries: [Entry]) -> String {
        // Codex puts an ID that's too long into words instead.
        guard entries.allSatisfy({ $0.id.utf8.count <= limit }) else {
            return entries.map { entry in
                let question = repeated(entry.question)
                // With "Re: ", Codex leaves the question's `$` and `@` alone.
                return (question.contains { "$@".contains($0) } ? "> Re: " + question : quoted(question)) + "\n\n" + entry.answer
            }.joined(separator: "\n\n")
        }
        // Codex reads `$` and `@` in a message as skills and mentions: only the user's own words may name one.
        func inert(_ text: String) -> String { json(text).replacingOccurrences(of: "$", with: "\\u0024").replacingOccurrences(of: "@", with: "\\u0040") }
        let rows = entries.map { "{\"answer\":\(json($0.answer)),\"question\":\(inert(repeated($0.question))),\"questionItemId\":\(inert($0.id))}" }
        return "\(opening)\n[\(rows.joined(separator: ","))]\n\(closing)"
    }
    /// The answers in a message that's nothing but such a reply; nil for any other message.
    static func parse(_ text: String) -> [Entry]? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Codex's editor extension puts what's open in the editor in front of a message.
        if text.hasPrefix("# Context from my IDE setup:\n"), let request = text.range(of: "\n## My request for Codex:\n", options: .backwards) {
            text = text[request.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix(opening), text.hasSuffix(closing), text.utf8.count > opening.utf8.count + closing.utf8.count,
              let value = try? JSONSerialization.jsonObject(with: Data(text.dropFirst(opening.count).dropLast(closing.count).utf8)) else { return nil }
        let rows = value as? [Any] ?? [value]
        let entries = rows.compactMap { row -> Entry? in
            guard let row = row as? Object, let id = row["questionItemId"] as? String, let question = row["question"] as? String, let answer = row["answer"] as? String else { return nil }
            return Entry(id: id, question: question, answer: answer)
        }
        return entries.isEmpty || entries.count != rows.count ? nil : entries
    }
    /// A user message as people read it: a reply's questions and answers, anything else as it is.
    static func shown(_ text: String) -> String { parse(text).map(words) ?? text }
    private static func words(_ entries: [Entry]) -> String { entries.map { quoted($0.question) + "\n\n" + $0.answer }.joined(separator: "\n\n") }

    /// Whether a message quotes the question above an answer in the user's own words: what Codex's terminal puts
    /// in the prompt box when the turn ends before an answer is sent, and any client's answer to a question whose ID is
    /// too long for the usual form.
    static func quotes(_ text: String, _ question: String) -> Bool {
        let lines = quoted(repeated(question, lines: true)) + (question.utf8.count > limit ? "…" : "")
        return [lines, quoted(repeated(question))].contains { quote in
            ["> ", "> Re: "].contains { prefix in
                text.range(of: prefix + quote.dropFirst(2) + "\n\n").map { !text[$0.upperBound...].allSatisfy(\.isWhitespace) } == true
            }
        }
    }
    private static func quoted(_ question: String) -> String {
        // By bytes: Swift has "\r\n" as one character, and Foundation on Linux doesn't find the "\n" in it.
        var lines = question.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { String(decoding: $0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0, as: UTF8.self) }
        // As Rust's `lines()`: a final newline starts no line.
        if lines.count > 1, lines.last == "" { lines.removeLast() }
        return lines.enumerated().map { $0 > 0 && $1.isEmpty ? ">" : "> " + $1 }.joined(separator: "\n")
    }
    private static func repeated(_ question: String, lines: Bool = false) -> String {
        var cut = question
        while cut.utf8.count > limit { cut.unicodeScalars.removeLast() }
        return lines ? cut : String(String.UnicodeScalarView(cut.unicodeScalars.map { $0 == "\n" || $0 == "\r" ? " " : $0 }))
    }
    private static func json(_ text: String) -> String {
        (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }
}

/// How far ymux has seen what's asked and answered in a Codex conversation: this turn, and whether all of it. Apart from
/// `reportedTurnID`, which moves on with every turn that ends, also while ymux still reads earlier ones.
struct AskedProgress: Codable, Equatable { var threadID: String, turnID: String, complete: Bool }

/// Reading what happened in a conversation before this connection to Codex.
struct AskedCatchUp {
    enum State { case reading, done, failed }
    /// `id`: one reading of it, as a conversation can be left and opened again on the same connection.
    let id = UUID()
    var threadID: String, connection: Int, state = State.reading
    /// Meanwhile, from the live conversation: how far it is, and what the user wrote.
    var live: AskedProgress?, messages: [String] = []
}

/// An answer on its way to Codex, and whether it has shown up in the conversation.
struct AskedAnswer { var sessionID: String, message: String, arrived = false }

@MainActor extension Coordinator {
    func isHeldUp(_ sessionID: String) -> Bool { attention.contains { $0.sessionID == sessionID && $0.holdsAgent } }
    /// How many a session remembers, so that reading a turn again doesn't bring back one that's over.
    nonisolated static let rememberedAskedQuestions = 30
    /// Read at most of what ran while ymux wasn't connected: the latest turns, and pages of each turn's items.
    nonisolated static let askedCatchUpTurns = 20, askedCatchUpPages = 20
    /// The lead's inbox record of them: apart from "Needs human input", which is over when the request is.
    nonisolated static let askedUpdate = "Asked the user"
    nonisolated static let askedPrefix = "codex-asked:"
    nonisolated static func askedID(_ session: String, _ asked: AskedQuestions) -> String { askedPrefix + session + ":" + asked.itemID }

    /// Takes a Codex item that asks something; false for any other.
    func noteAskedQuestions(_ sessionID: String, item: Object, tellsLead: Bool = true, now: Date = Date()) -> Bool {
        guard AskedQuestions.isAsked(item) else { return false }
        guard let i = state.sessions.firstIndex(where: { $0.id == sessionID }), let asked = AskedQuestions(item: item, threadID: state.sessions[i].threadID, now: now) else { return true }
        var known = (state.sessions[i].askedQuestions ?? []).filter { $0.threadID == asked.threadID }
        guard !known.contains(where: { $0.itemID == asked.itemID }) else { return true }
        known.append(asked)
        while known.count > Self.rememberedAskedQuestions { known.remove(at: known.firstIndex { !$0.isOpen } ?? 0) }
        state.sessions[i].askedQuestions = known
        if tellsLead { enqueueUpdate(from: sessionID, kind: Self.askedUpdate, detail: Self.askedDetail(state.sessions[i])) }
        saveUI()
        return true
    }
    nonisolated private static func askedDetail(_ session: Session) -> String {
        let open = (session.askedQuestions ?? []).flatMap(\.questions).filter { $0.outcome == nil }
        return "It goes on without waiting for the answer: " + String(open.map(\.title).joined(separator: "\n").prefix(4000))
    }
    /// A user message in the agent's conversation, from any client: closes what it answers.
    func noteAskedAnswers(_ sessionID: String, message: String) {
        // It can answer a question from a turn that ymux still has to read.
        if askedCatchUp(sessionID)?.state == .reading { askedCatchUps[sessionID]?.messages.append(message) }
        closeAnswered(sessionID, message)
    }
    private func closeAnswered(_ sessionID: String, _ message: String) {
        guard state.sessions.first(where: { $0.id == sessionID })?.askedQuestions != nil else { return }
        for (id, answer) in answeringAsked where answer.sessionID == sessionID && answer.message == message.trimmingCharacters(in: .whitespacesAndNewlines) { answeringAsked[id]?.arrived = true }
        let replies = CodexQuestionReply.parse(message)
        closeAskedQuestions(sessionID, as: .answered) { asked, index in
            guard let replies else { return CodexQuestionReply.quotes(message, asked.questions[index].title) }
            // An older desktop app names the item instead of one question of it.
            return replies.contains { $0.id == asked.itemID || $0.id == CodexQuestionReply.id(item: asked.itemID, index: index) }
        }
    }
    func closeAskedQuestions(_ sessionID: String, as outcome: AskedQuestions.Outcome, where matches: (AskedQuestions, Int) -> Bool) {
        guard let i = state.sessions.firstIndex(where: { $0.id == sessionID }), var known = state.sessions[i].askedQuestions else { return }
        var closed = false
        for a in known.indices {
            let asked = known[a]
            for q in asked.questions.indices where asked.questions[q].outcome == nil && matches(asked, q) { known[a].questions[q].outcome = outcome; closed = true }
        }
        guard closed else { return }
        state.sessions[i].askedQuestions = known
        showAskedQuestions()
        // The lead's unread record names what's still open.
        for u in (state.supervisorUpdates ?? []).indices.reversed() where state.supervisorUpdates![u].sourceID == sessionID && state.supervisorUpdates![u].kind == Self.askedUpdate && state.supervisorUpdates![u].delivery == "pending" {
            if known.contains(where: \.isOpen) { state.supervisorUpdates![u].detail = Self.askedDetail(state.sessions[i]) } else { state.supervisorUpdates!.remove(at: u) }
        }
        saveUI()
    }
    /// Makes `attention` list the open questions, after anything that can change which those are: every save. A question
    /// belongs to the conversation it was asked in, and an archived agent or a finished goal asks nothing more.
    func showAskedQuestions() {
        var open: [Attention] = []
        for i in state.sessions.indices where state.sessions[i].askedQuestions?.contains(where: \.isOpen) == true {
            let s = state.sessions[i]
            guard !s.archived, !s.isHistoryOnly, !view.isOnFinishedGoal(s) else { continue }
            for asked in s.askedQuestions ?? [] where asked.isOpen && asked.threadID == s.threadID {
                let id = Self.askedID(s.id, asked)
                open.append(Attention(id: id, wireID: id, method: Attention.codexAsked, params: asked.params, sessionID: s.id, generation: 0, receivedAt: asked.askedAt))
            }
        }
        let shown = attention.filter { $0.method == Attention.codexAsked }
        guard shown.map(\.id) != open.map(\.id) || zip(shown, open).contains(where: { jsonText($0.params) != jsonText($1.params) }) else { return }
        attention = attention.filter { $0.method != Attention.codexAsked } + open
    }

    /// Sends the user's answers as their message to the agent, or closes the questions without telling it.
    func answerAskedQuestions(_ request: Attention, response: Object) async throws {
        let id = request.sessionID, over = YmuxError.message("This question is no longer open")
        func open() -> AskedQuestions? {
            // Not listed: its goal was finished, or its agent archived.
            guard let s = state.sessions.first(where: { $0.id == id }), s.provider == .codex, attention.contains(where: { $0.id == request.id }) else { return nil }
            return s.askedQuestions?.first { Self.askedID(id, $0) == request.id && $0.isOpen && $0.threadID == s.threadID }
        }
        func openAndFree() throws -> AskedQuestions {
            guard let asked = open() else { throw over }
            guard answeringAsked[request.id] == nil else { throw YmuxError.message("This answer is already on its way") }
            // A move, a model change or a new conversation takes the question along as it is now.
            try ensureSessionNotMoving(id)
            guard !inFlight.contains(id), !switchingModels.contains(id) else { throw YmuxError.message("ymux is handing the agent something right now; try again in a moment") }
            return asked
        }
        if string(response["decision"]) == AgentRequestCard.dismiss {
            let asked = try openAndFree()
            closeAskedQuestions(id, as: .dismissed) { other, _ in other.itemID == asked.itemID }
            return
        }
        guard open() != nil else { throw over }
        // Another client can have answered it while ymux wasn't connected.
        try await finishAskedCatchUp(id)
        let asked = try openAndFree()
        let given = object(response["answers"])
        let entries = try asked.questions.indices.filter { asked.questions[$0].outcome == nil }.map { index in
            let answer = (object(given[String(index)])["answers"] as? [String] ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else { throw YmuxError.message(asked.questions.count > 1 ? "Answer every question, or dismiss them" : "Type an answer") }
            return CodexQuestionReply.Entry(id: CodexQuestionReply.id(item: asked.itemID, index: index), question: asked.questions[index].title, answer: answer)
        }
        let message = CodexQuestionReply.message(entries)
        answeringAsked[request.id] = AskedAnswer(sessionID: id, message: message); inFlight.insert(id)
        defer { answeringAsked[request.id] = nil; inFlight.remove(id) }
        do {
            // Until the message goes out, another client can answer, and the connection can be a new one.
            try await promptAsAnswer(id, message) {
                guard open() == asked else { throw over }
                guard !self.client.connected || self.askedCatchUp(id)?.state == .done else { throw Self.askedStillReading }
            }
        }
        // Codex didn't confirm it, but this very message has arrived.
        catch where error is SessionPromptUnconfirmed && answeringAsked[request.id]?.arrived == true {}
        closeAskedQuestions(id, as: .answered) { other, _ in other.itemID == asked.itemID }
        // The goal manager's and quick chat's pages show what the user answered.
        guard state.sessions.contains(where: { $0.id == id && $0.threadID == asked.threadID }) else { return }
        if recordDiscussionUserMessage(id, text: CodexQuestionReply.shown(message)) != nil { saveUI() }
    }
    /// The agent works while the user writes, so its turn can end just as the answer goes to it: then it starts a turn.
    private func promptAsAnswer(_ id: String, _ message: String, stillOpen: @MainActor () throws -> Void) async throws {
        for attempt in 0... {
            let turn = state.sessions.first { $0.id == id }?.activeTurn
            try stillOpen()
            do { _ = try await promptSession(id, text: message, answering: true, beforeCodex: stillOpen); return }
            catch where error is NothingDelivered && turn != nil && attempt < 3 {
                for _ in 0..<20 where state.sessions.first(where: { $0.id == id })?.activeTurn == turn { try await Task.sleep(nanoseconds: 50_000_000) }
            }
        }
    }

    nonisolated private static let askedStillReading = YmuxError.message("ymux is still reading what happened while it wasn’t connected to Codex; try again in a moment")

    /// The catch-up of the session's conversation on this connection; nil before it starts.
    func askedCatchUp(_ id: String) -> AskedCatchUp? {
        guard let known = askedCatchUps[id], known.connection == generation, known.threadID == state.sessions.first(where: { $0.id == id })?.threadID else { return nil }
        return known
    }
    /// Whether the agent may have asked something that ymux hasn't read yet. One that Codex unloaded had settled, and
    /// its goal was finished: nothing it asked is still open.
    func mayHaveAskedMore(_ s: Session) -> Bool { s.provider == .codex && client.connected && !deferredThreads.contains(s.id) && askedCatchUp(s.id)?.state != .done }

    /// ymux stops following the conversation, so what it has read of it is out of date from now on.
    func endAskedCatchUp(thread: String) { askedCatchUps = askedCatchUps.filter { $0.value.threadID != thread } }

    /// Reads what was asked and answered while ymux didn't follow the conversation, once each time it follows it. It starts
    /// with the first that ymux gets of the conversation, before that changes the session. `turns`: the latest ones, nil
    /// when not known. `again`: also when reading it has failed.
    func startAskedCatchUp(_ id: String, turns: [Object]? = nil, again: Bool = false) {
        guard client.connected, let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        if let known = askedCatchUp(id), !(again && known.state == .failed) { return }
        let s = state.sessions[i]
        guard s.provider == .codex, !s.threadID.isEmpty, !s.archived, !s.isHistoryOnly, !deferredThreads.contains(id) else { return }
        // A session from before ymux kept this has what it reported, or the turn it was in. Without either, its first turn
        // can have started just as the connection went, so read all there is ("" is no turn's ID).
        let from = s.askedProgress.flatMap { $0.threadID == s.threadID ? $0 : nil }
            ?? s.reportedTurnID.map { AskedProgress(threadID: s.threadID, turnID: $0, complete: true) }
            ?? s.activeTurn.map { AskedProgress(threadID: s.threadID, turnID: $0, complete: false) }
            ?? (turns.map { !$0.isEmpty } ?? restoresInFlight.contains(id) ? AskedProgress(threadID: s.threadID, turnID: string(turns?.first?["id"]), complete: false) : nil)
        let reading = AskedCatchUp(threadID: s.threadID, connection: generation, state: from == nil ? .done : .reading)
        askedCatchUps[id] = reading
        guard let from else { return }
        state.sessions[i].askedProgress = from
        // It holds on to the connection only, not to the coordinator.
        Task { [weak self, client, pause = askedCatchUpPause] in
            for attempt in 0..<4 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: pause) }
                guard client.connected, self?.askedCatchUp(id)?.id == reading.id else { break }
                if let missed = try? await Self.missedItems(client, since: from, turns: attempt == 0 ? turns ?? [] : []) {
                    self?.endAskedCatchUp(id, reading: reading.id, from: from, missed: missed); return
                }
            }
            // It couldn't be read, or it's another conversation now. Reading it again starts from the same turn.
            if self?.askedCatchUps[id]?.id == reading.id { self?.askedCatchUps[id]?.state = .failed }
        }
    }
    /// The conversation's turns since `from`, and what's in them.
    private static func missedItems(_ client: RPCClient, since from: AskedProgress, turns known: [Object]) async throws -> (turns: [Object], items: [Object]) {
        var turns = known
        if !turns.contains(where: { string($0["id"]) == from.turnID }) {
            do {
                let page = try await client.call("thread/turns/list", ["threadId": from.threadID, "limit": turnListPageSize, "sortDirection": "desc", "itemsView": "notLoaded"], timeout: 120)
                turns = (page["data"] as? [Object] ?? []).reversed()
            } catch let refused as CodexRefused where !refused.mayPass { turns = [] }
        }
        let start = turns.lastIndex { string($0["id"]) == from.turnID }.map { from.complete ? $0 + 1 : $0 } ?? 0
        let missed = Array(turns[start...].suffix(askedCatchUpTurns))
        var items: [Object] = []
        for turn in missed {
            var read: [Object] = [], cursor: String?
            for _ in 0..<askedCatchUpPages {
                var params: Object = ["threadId": from.threadID, "turnId": string(turn["id"]), "limit": itemPageSize, "sortDirection": "desc",
                                      "deferOutput": ["commandExecution": true, "mcpToolCall": true] as Object]
                if let cursor { params["cursor"] = cursor }
                do {
                    let page = try await client.call("thread/items/list", params, timeout: 120)
                    read += (page["data"] as? [Object] ?? []).map { object($0["item"]) }
                    cursor = page["nextCursor"] as? String
                }
                // An older Codex can't list items, and has no such questions; and a turn can be gone.
                catch let refused as CodexRefused where !refused.mayPass { cursor = nil }
                if cursor == nil { break }
            }
            items += read.reversed()
        }
        return (missed, items)
    }
    private func endAskedCatchUp(_ id: String, reading: UUID, from: AskedProgress, missed: (turns: [Object], items: [Object])) {
        let thread = from.threadID
        // Everything at once, so that nobody hears of a question that has its answer.
        guard let i = state.sessions.firstIndex(where: { $0.id == id }), !state.sessions[i].archived, let now = askedCatchUp(id), now.id == reading else {
            // Archived, or in another conversation: this is of no use, also if it comes back.
            if askedCatchUps[id]?.id == reading { askedCatchUps[id] = nil }
            return
        }
        func open() -> Set<String> { Set((state.sessions[i].askedQuestions ?? []).filter { $0.isOpen && $0.threadID == thread }.map(\.itemID)) }
        let before = open()
        for item in missed.items where !noteAskedQuestions(id, item: item, tellsLead: false) && string(item["type"]) == "userMessage" { closeAnswered(id, Self.userText(item)) }
        for message in now.messages { closeAnswered(id, message) }
        if !open().isSubset(of: before) { enqueueUpdate(from: id, kind: Self.askedUpdate, detail: Self.askedDetail(state.sessions[i])) }
        askedCatchUps[id]?.state = .done; askedCatchUps[id]?.messages = []
        state.sessions[i].askedProgress = now.live ?? missed.turns.last.map { AskedProgress(threadID: thread, turnID: string($0["id"]), complete: string($0["status"]) != "inProgress") } ?? from
        saveUI()
    }
    /// Notes how far the live conversation is. What ymux still has to read, or couldn't, stays where the next reading starts.
    func noteAskedProgress(_ i: Int, turn: String, complete: Bool) {
        let id = state.sessions[i].id, progress = AskedProgress(threadID: state.sessions[i].threadID, turnID: turn, complete: complete)
        switch askedCatchUp(id)?.state {
        case .reading: askedCatchUps[id]?.live = progress
        case .done: state.sessions[i].askedProgress = progress
        case .failed, nil: break
        }
    }
    /// Waits until ymux follows the conversation and has read what it missed of it.
    private func finishAskedCatchUp(_ id: String) async throws {
        for _ in 0..<200 where restoringSessionIDs.contains(id) { try await Task.sleep(nanoseconds: 50_000_000) }
        guard !restoringSessionIDs.contains(id) else { throw Self.askedStillReading }
        // Launch and reconnects leave a finished goal's thread alone, and restoring one can fail.
        if client.connected, deferredThreads.contains(id) || restoreFailures[id] != nil {
            guard !restoreStopped(id) else { throw YmuxError.message("ymux couldn’t restore this agent. Refresh its status first, or answer in its terminal") }
            try await refresh(id)
        }
        startAskedCatchUp(id, again: true)
        for _ in 0..<200 where askedCatchUp(id)?.state == .reading { try await Task.sleep(nanoseconds: 50_000_000) }
        switch askedCatchUp(id)?.state {
        case .reading: throw Self.askedStillReading
        case .failed: throw YmuxError.message("ymux couldn’t read what happened while it wasn’t connected to Codex. Try again, or answer in the agent’s terminal")
        case .done, nil: break
        }
    }
    nonisolated static func userText(_ item: Object) -> String {
        (item["content"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n")
    }
}
