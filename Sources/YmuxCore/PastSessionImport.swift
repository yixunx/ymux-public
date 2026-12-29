import Foundation
import YmuxProtocol

/// Conversations from before ymux kept them (#479). Their discussions are gone, but each
/// session remembers its earlier provider conversations (`previousThreadIDs`), and the provider
/// often still has the transcript. The first time the Past Sessions tab opens, those are read
/// and added, marked as read from a transcript.
///
/// A transcript has what was submitted, not who wrote it. ymux's own prompts are told apart by
/// what ymux puts in them: Claude Code and Pi get the user's messages with a line that says so,
/// and the goal manager's automatic prompts start with fixed words.
enum PastTranscript {
    struct Reading: Sendable {
        var entries: [GoalLedgerEntry] = []
        /// As the provider names it.
        var model: String?
    }
    static let submittedByUser = "The user submitted through ymux:\n"
    private static let fromPlugin = "The ymux plugin sent a message:\n"
    private static let applicationContext = "\n\n<ymux-application-context>\n"
    private static let attachments = "\n\nFiles the user attached, which you can read at these paths:\n"

    /// What one submitted prompt was: the user's message, or what started ymux's own turn.
    enum Prompt: Equatable { case user(String, note: String?), automatic(String) }
    /// `origin` is Claude Code's, when the transcript has one.
    static func prompt(_ text: String, origin: String? = nil) -> Prompt? {
        var text = text
        if let context = text.range(of: applicationContext) { text = String(text[..<context.lowerBound]) }
        if text.hasPrefix(fromPlugin) { text.removeFirst(fromPlugin.count) }
        let marked = text.hasPrefix(submittedByUser)
        if marked { text.removeFirst(submittedByUser.count) }
        if let files = text.range(of: attachments) { text = String(text[..<files.lowerBound]) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("ymux goal reconciliation") { return .automatic("A goal changed") }
        if text.hasPrefix("ymux inbox delivery:") { return .automatic("New messages in its inbox") }
        if text.hasPrefix("The user handed off a discussion from ymux quick chat"), let end = text.range(of: "\n\n") {
            return .user(text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines), note: "Handed off from quick chat")
        }
        if !marked, let origin, !PromptAuthor.personOrigins.contains(origin) { return .automatic(origin == "plugin" ? "An update from ymux" : PromptAuthor.trigger(origin)) }
        return .user(text, note: nil)
    }

    /// Builds the discussion from prompts and the last answer each one got.
    struct Builder {
        let authorID: String, author: String
        private(set) var reading = Reading()
        private var trigger: String?, answer: (id: String, text: String, date: Date, model: String?)?
        init(authorID: String, author: String) { self.authorID = authorID; self.author = author }
        mutating func prompted(_ prompt: Prompt, id: String, date: Date) {
            finishTurn()
            switch prompt {
            case .automatic(let reason): trigger = reason
            case .user(let text, let note):
                trigger = nil
                reading.entries.append(GoalLedgerEntry(id: id, author: "You", authorID: "human", kind: "reply", body: String(text.prefix(32000)), quotedAction: note, createdAt: date))
            }
        }
        mutating func answered(_ text: String, id: String, date: Date, model: String? = nil) {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let model, !model.isEmpty, model != "<synthetic>" { reading.model = model }
            guard !text.isEmpty else { return }
            answer = (id, text, date, model)
        }
        mutating func finishTurn() {
            guard let answer else { return }
            var entry = GoalLedgerEntry(id: answer.id, author: author, authorID: authorID, kind: trigger == nil ? "message" : "update", body: InlineApp.strippingHostFields(Coordinator.clippedReply(answer.text)), quotedAction: trigger, createdAt: answer.date)
            entry.model = answer.model
            reading.entries.append(entry)
            self.answer = nil
        }
        mutating func finish() -> Reading { finishTurn(); reading.entries = reading.entries.suffix(ManagerDiscussion.limit); return reading }
    }
    private static func date(_ value: Any?) -> Date? {
        if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1000 : seconds) }
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// Claude Code's `<thread>.jsonl`: prompts and answers, without tool calls, subagents,
    /// summaries and the commands typed in the terminal.
    static func claude(_ url: URL, builder: Builder) -> Reading? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        var builder = builder
        let user = Data(#""type":"user""#.utf8), assistant = Data(#""type":"assistant""#.utf8), toolResult = Data(#""tool_use_id":""#.utf8)
        for line in data.split(separator: 10) {
            // Most of a transcript is tool output; only rows that can be messages are decoded.
            guard line.range(of: assistant) != nil || (line.range(of: user) != nil && line.range(of: toolResult) == nil),
                  let row = try? JSONSerialization.jsonObject(with: Data(line)) as? Object, row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true,
                  row["isCompactSummary"] as? Bool != true, row["isVisibleInTranscriptOnly"] as? Bool != true else { continue }
            let message = object(row["message"]), blocks = message["content"] as? [Object] ?? []
            let text = message["content"] as? String ?? blocks.filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n\n")
            let id = string(row["uuid"]), time = date(row["timestamp"]) ?? Date()
            switch string(row["type"]) {
            case "assistant": builder.answered(text, id: id, date: time, model: string(message["model"]))
            case "user":
                guard !text.hasPrefix("<command-"), !text.hasPrefix("<local-command-"), !text.hasPrefix("<bash-"), !text.hasPrefix("[Request interrupted") else { continue }
                let origin = row["origin"].map { string(object($0)["kind"]) }
                if let prompt = prompt(text, origin: origin?.isEmpty == true ? nil : origin) { builder.prompted(prompt, id: id, date: time) }
            default: continue
            }
        }
        return builder.finish()
    }
    static func pi(_ url: URL, threadID: String, builder: Builder) -> Reading? {
        guard let data = try? Data(contentsOf: url), let conversation = try? PiNativeSession.checkpoint(data, threadID: threadID) else { return nil }
        // The checkpoint leaves out when each message was sent.
        var times: [String: Date] = [:], models: [String: String] = [:]
        for line in data.split(separator: 10) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? Object, !string(row["id"]).isEmpty else { continue }
            times[string(row["id"])] = date(row["timestamp"]); models[string(row["id"])] = object(row["message"])["model"] as? String
        }
        var builder = builder
        for message in conversation["messages"] as? [Object] ?? [] {
            let id = string(message["entryId"]), time = times[id] ?? Date()
            let text = (message["content"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n\n")
            switch string(message["role"]) {
            case "user": if let prompt = prompt(text) { builder.prompted(prompt, id: id, date: time) }
            case "assistant": builder.answered(text, id: id, date: time, model: models[id])
            default: continue
            }
        }
        return builder.finish()
    }
    /// Codex's turns, oldest first, with their summaries: the first user message and the final answer.
    static func codex(_ turns: [Object], builder: Builder) -> Reading {
        var builder = builder, latest = Date(timeIntervalSince1970: 0)
        for turn in turns {
            let items = turn["items"] as? [Object] ?? [], id = string(turn["id"])
            let started = date(turn["startedAt"]) ?? latest, ended = date(turn["completedAt"]) ?? started
            latest = ended
            for item in items where string(item["type"]) == "userMessage" {
                let text = CodexQuestionReply.shown((item["content"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: "\n\n"))
                if let prompt = prompt(text) { builder.prompted(prompt, id: "prompt-" + (string(item["id"]).isEmpty ? id : id + "-" + string(item["id"])), date: started) }
            }
            if let answer = items.last(where: { string($0["type"]) == "agentMessage" && !AskedQuestions.isAsked($0) }) { builder.answered(string(answer["text"]), id: "turn-" + id, date: ended) }
        }
        return builder.finish()
    }
}

@MainActor extension Coordinator {
    /// Sessions that were `kind`, and the provider conversations each had before its current one.
    private func earlierThreads(_ kind: SessionDiscussionKind) -> [(session: Session, thread: String)] {
        let current = Set(kind == .goalManager ? view.goalManagers.map(\.id) : [view.quickChat?.id].compactMap { $0 })
        return state.sessions.reversed().flatMap { session -> [(Session, String)] in
            guard !session.isHistoryOnly, session.parentID == nil, session.goalID == nil, session.coordinatorGoalID == nil else { return [] }
            switch kind {
            case .goalManager: guard session.manager else { return [] }
            case .quickChat: guard session.isQuickChat || session.isReplacedQuickChat else { return [] }
            }
            // A conversation that went on with another provider is the later one's beginning.
            let continued = Set((session.conversationHistory ?? []).map(\.threadID))
            let threads = (session.previousThreadIDs ?? []) + (current.contains(session.id) ? [] : [session.threadID])
            return threads.reversed().filter { !$0.isEmpty && !continued.contains($0) }.map { (session, $0) }
        }
    }
    /// Adds what the providers still have of conversations from before ymux kept them. Does its
    /// work once; when Codex isn't connected, what only it can have is looked for the next time.
    public func importEarlierSessions(_ kind: SessionDiscussionKind) async {
        guard !importingPastSessions.contains(kind) else { return }
        importingPastSessions.insert(kind); defer { importingPastSessions.remove(kind) }
        let store = pastSessions, done = "imported:" + kind.rawValue
        let earlier = earlierThreads(kind)
        do {
            let threads = earlier.map(\.thread) + [done]
            let known = try await store.background { try $0.knownThreads(threads) }
            guard !known.contains(done) else { return }
            var complete = true
            for (session, thread) in earlier where !known.contains(thread) {
                guard let found = try await transcript(thread, of: session) else { complete = false; continue }
                guard let found, PastSession.hasMessages(found.reading.entries) else { try await store.background { try $0.noteThreads([thread]) }; continue }
                try await keepTranscript(found.reading, provider: found.provider, thread: thread, session: session, kind: kind)
            }
            if complete { try await store.background { try $0.noteThreads([done]) } }
        } catch { errorMessage = "Earlier conversations couldn't be read: \(error.localizedDescription)" }
    }
    /// The conversation as its provider has it; `.some(nil)` when none does, nil when that isn't known.
    private func transcript(_ thread: String, of session: Session) async throws -> (provider: AgentProvider, reading: PastTranscript.Reading)?? {
        let builder = PastTranscript.Builder(authorID: session.id, author: session.title)
        let workspace = session.workspace, projects = claudeProjectsDirectory, location = piSessionLocation
        let local = await Task.detached(priority: .utility) { () -> (AgentProvider, PastTranscript.Reading)? in
            if let url = Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects), let reading = PastTranscript.claude(url, builder: builder) { return (.claude, reading) }
            if let url = PiNativeSession.find(thread, cwd: workspace, location: location), let reading = PastTranscript.pi(url, threadID: thread, builder: builder) { return (.pi, reading) }
            return nil
        }.value
        if let local { return .some(local) }
        guard client.connected else { return nil }
        var probe = session; probe.threadID = thread
        do { return .some((.codex, PastTranscript.codex(try await listTurns(probe, itemsView: "summary", pageSize: Self.turnListPageSize), builder: builder))) }
        catch {
            // Codex answered that it doesn't have it. Otherwise nothing is known yet.
            guard client.connected, !error.localizedDescription.contains("timed out") else { return nil }
            return .some(nil)
        }
    }
    private func keepTranscript(_ reading: PastTranscript.Reading, provider: AgentProvider, thread: String, session: Session, kind: SessionDiscussionKind) async throws {
        var saved = Session(projectID: session.projectID, title: session.title, workspace: session.workspace, manager: session.manager, readOnly: session.readOnly)
        saved.id = session.id; saved.standalone = session.standalone; saved.threadID = thread; saved.threadStartedAt = reading.entries.first?.createdAt
        // Says it has been used, so it's resumed and not taken for a blank one.
        saved.intent = reading.entries.last { $0.authorID == "human" }?.body ?? ""
        saved.latestOutput = reading.entries.last { $0.authorID != "human" }?.body ?? ""
        saved.lastOutcome = "completed"; saved.reviewToolRevision = session.reviewToolRevision
        // A transcript names the model, perhaps a dated release of it, but not the effort.
        let name = reading.model.map { name in (state.settings.modelCatalog ?? []).first { $0.provider == provider && !$0.model.isEmpty && name.hasPrefix($0.model) }?.model ?? name }
        if name != nil || provider != .codex { saved.modelChoice = ModelChoice(provider: provider, model: name ?? "", effort: "") }
        var past = PastSession.describing(reading.entries, id: "thread-" + thread, kind: kind, session: saved, sessionID: session.id,
                                          projectName: self.projects.first { $0.id == session.projectID }?.name)
        past.fromTranscript = true
        if past.model?.model.isEmpty == true { past.model = nil }
        let binding = SavedTranscript(past: past, binding: PastSessionBinding(session: saved), entries: reading.entries)
        try await pastSessions.background { try $0.save(binding.past, binding: binding.binding, entries: binding.entries) }
        NotificationCenter.default.post(name: .pastSessionsChanged, object: self)
    }
    private struct SavedTranscript: @unchecked Sendable { var past: PastSession, binding: PastSessionBinding, entries: [GoalLedgerEntry] }
}
