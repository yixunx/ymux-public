import Foundation

/// The goal manager's discussion (#280): what the user said to the top-level goal manager
/// and its replies, shown like a goal's discussion on the Mac's goal manager page and the
/// phone's Manager tab.
///
/// It belongs to one manager session and one conversation. ymux writes it itself; the
/// manager has no tool for it. The user's messages are recorded where they reach the
/// manager (its page, the phone, the control socket, quick chat's handoff, its terminal),
/// and each turn's final answer when the turn ends. A turn the user didn't start (ymux
/// delivering an inbox message or a goal review, or Claude Code starting one for its own
/// prompt, #381) records its answer as an `update` that names what started it, or a
/// quiet `status` line when there is nothing new. Starting a fresh conversation (`/clear` in its terminal, or
/// `clearGoalManager`) empties it, after saving it to Past Sessions (#479, PastSessions.swift);
/// a model change, a fork or compaction doesn't.
///
/// Quick chat keeps one too (#303), in `Snapshot.quickChatDiscussion`, recorded the same way
/// for the current quick chat session: its page's messages, its terminal, its final answers,
/// and a line when its model changes. Its Clear is `clearQuickChat`.
public struct ManagerDiscussion: Codable, Equatable, Sendable {
    /// Frozen at the first prompt, even after older entries fall off. Rename overrides it.
    public var name: String?
    var recentGoalIDs: [String]?
    /// The goal manager session it belongs to. Another manager starts with an empty one.
    public var sessionID: String
    /// Oldest first, at most `limit`. Entry kinds: `reply` (the user), `message` (the
    /// manager answering the user) and `update` (the manager's answer to a turn ymux
    /// started; `quotedAction` names what started it). A `status` line leaves the unread mark alone.
    public var entries: [GoalLedgerEntry] = []
    /// What started the manager's current turn when it wasn't the user, for its answer's
    /// trigger line; nil when the user started it (or it's unknown).
    public var turnTrigger: String?
    /// How many times it was cleared, so a client can tell a clear from an empty discussion.
    public var clears: Int?
    /// The request IDs of the latest clears, so a repeated `manager.clear` does nothing.
    public var clearRequestIDs: [String]?
    /// When the manager answered since the user last looked at its page, as a goal's
    /// `unseenUpdateAt`: the sidebar shows its row as unread.
    public var unseenAt: Date?
    /// Entries recorded as the user's that were Claude Code's own (#381), as they were saved.
    /// `entries` shows a status line with the same ID in each one's place.
    public var relabeledEntries: [GoalLedgerEntry]?
    /// Which conversation this is (#479): Past Sessions keeps it under this ID, also when it's
    /// restored and saved again. The first entry's ID, set with that entry.
    public var conversationID: String?
    /// The same for a discussion from before it was recorded. Nil when there are no entries.
    var conversation: String? { conversationID ?? entries.first?.id }
    public init(sessionID: String) { self.sessionID = sessionID }

    /// Older entries are dropped past this; the provider's own transcript keeps everything.
    public static let limit = 1000
    /// How many clear request IDs are remembered.
    static let clearRequestLimit = 20
    /// The label of a turn ymux started, from `send`'s caller.
    static func triggerLabel(caller: String, sessions: [Session]) -> String? {
        switch caller {
        case "human": return nil
        case "goal-review": return "A goal changed"
        case "inbox": return "New messages in its inbox"
        default:
            if caller.hasPrefix("manager:") {
                let id = String(caller.dropFirst(8))
                return "A message from " + (sessions.first { $0.id == id }?.title ?? "another agent")
            }
            return "An update from ymux"
        }
    }
}

extension WorkspaceView {
    /// The current goal manager's discussion, oldest first; empty when there's none.
    public var managerDiscussion: [GoalLedgerEntry] {
        guard let discussion = state.managerDiscussion, let manager = topManager, discussion.sessionID == manager.id else { return [] }
        return discussion.entries
    }
    /// Whether the goal manager answered since the user last looked at its page.
    public var managerDiscussionUnseen: Bool {
        guard let discussion = state.managerDiscussion, discussion.sessionID == topManager?.id else { return false }
        return discussion.unseenAt != nil && !discussion.entries.isEmpty
    }
    /// How many times the current goal manager's discussion was cleared.
    public var managerDiscussionClears: Int {
        guard let discussion = state.managerDiscussion, discussion.sessionID == topManager?.id else { return 0 }
        return discussion.clears ?? 0
    }
    /// The current quick chat's discussion (#303), oldest first; empty when there's none.
    public var quickChatDiscussion: [GoalLedgerEntry] {
        guard let discussion = state.quickChatDiscussion, let chat = quickChat, discussion.sessionID == chat.id else { return [] }
        return discussion.entries
    }
    /// Whether quick chat answered since the user last looked at its page.
    public var quickChatDiscussionUnseen: Bool {
        guard let discussion = state.quickChatDiscussion, discussion.sessionID == quickChat?.id else { return false }
        return discussion.unseenAt != nil && !discussion.entries.isEmpty
    }
    /// How many times the current quick chat's discussion was cleared.
    public var quickChatDiscussionClears: Int {
        guard let discussion = state.quickChatDiscussion, discussion.sessionID == quickChat?.id else { return 0 }
        return discussion.clears ?? 0
    }
}

@MainActor extension Coordinator {
    public var managerDiscussion: [GoalLedgerEntry] { view.managerDiscussion }

    public var quickChatDiscussion: [GoalLedgerEntry] { view.quickChatDiscussion }

    /// Where `sessionID`'s discussion is kept: the top goal manager's (#280) or the current
    /// quick chat's (#303). Nil for every other session, which has none.
    func discussionPath(_ sessionID: String) -> WritableKeyPath<Snapshot, ManagerDiscussion?>? {
        if topManager?.id == sessionID { return \.managerDiscussion }
        if view.goalManager(sessionID) != nil { return \.[additionalManager: sessionID] }
        if view.quickChat?.id == sessionID { return \.quickChatDiscussion }
        if view.quickChat(sessionID) != nil { return \.[additionalChat: sessionID] }
        return nil
    }
    func hasDiscussion(_ sessionID: String) -> Bool { discussionPath(sessionID) != nil }
    /// The discussion of `sessionID`. One that belonged to another session goes to Past Sessions.
    private func discussionState(_ sessionID: String, _ path: WritableKeyPath<Snapshot, ManagerDiscussion?>) -> ManagerDiscussion {
        if let current = state[keyPath: path], current.sessionID == sessionID { return current }
        return takeOverDiscussion(sessionID, isTopManager(sessionID) ? .goalManager : .quickChat)
    }
    private func isTopManager(_ sessionID: String) -> Bool { view.goalManager(sessionID) != nil }

    /// Adds an entry to the goal manager's or quick chat's discussion. Does nothing for
    /// other sessions. An answer (`message`, `update`) makes it unread; the user's own
    /// messages and ymux's status lines don't. Saving is the caller's: it is part of the
    /// change that made the entry.
    @discardableResult
    func appendDiscussionEntry(_ sessionID: String, _ entry: GoalLedgerEntry) -> Bool {
        guard let path = discussionPath(sessionID) else { return false }
        var discussion = discussionState(sessionID, path)
        guard !discussion.entries.contains(where: { $0.id == entry.id }) else { return false }
        discussion.entries.append(entry)
        if entry.authorID == "human", discussion.name == nil {
            discussion.name = PastSession.title(discussion.entries)
        }
        if discussion.conversationID == nil { discussion.conversationID = discussion.entries.first?.id }
        if ["message", "update"].contains(entry.kind) { discussion.unseenAt = entry.createdAt }
        if discussion.entries.count > ManagerDiscussion.limit { discussion.entries.removeFirst(discussion.entries.count - ManagerDiscussion.limit) }
        state[keyPath: path] = discussion
        return true
    }

    /// Records the user's message to the goal manager or quick chat. `typed`: it was typed in the
    /// terminal or Chat UI, where slash commands (`/clear`, `/model`) aren't messages.
    @discardableResult
    func recordDiscussionUserMessage(_ sessionID: String, text: String, typed: Bool = false, entryID: String? = nil, note: String? = nil, now: Date = Date()) -> String? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasDiscussion(sessionID), !body.isEmpty, !(typed && body.hasPrefix("/")) else { return nil }
        let entry = GoalLedgerEntry(id: entryID ?? UUID().uuidString, author: "You", authorID: "human", kind: "reply", body: String(body.prefix(32000)), quotedAction: note, createdAt: now)
        guard appendDiscussionEntry(sessionID, entry) else { return nil }
        // A reply from the phone or a second window also chooses where the next handoff goes.
        if view.goalManager(sessionID) != nil, view.recentManager?.id != sessionID,
           let index = state.sessions.firstIndex(where: { $0.id == sessionID }) {
            state.sessions[index].managerLastUsedAt = now
        }
        noteDiscussionTurnTrigger(sessionID, trigger: nil)
        return entry.id
    }

    /// Sends the message `entry` records, and takes the entry back when the send fails
    /// before reaching the agent: refused before a turn was asked for, or answered
    /// "not delivered". An outcome that's unknown (a timeout) keeps it, as it may have arrived.
    func deliveringDiscussionEntry<T>(_ entry: String?, to sessionID: String, _ send: () async throws -> T) async throws -> T {
        let earlier = Set(state.receipts.lazy.filter { $0.sessionID == sessionID }.map(\.id))
        do { return try await send() } catch {
            let attempted = state.receipts.contains { $0.representsInput && $0.sessionID == sessionID && !earlier.contains($0.id) && $0.state != "Not delivered" }
            if let entry, !attempted { removeDiscussionEntry(sessionID, entryID: entry) }
            throw error
        }
    }
    /// The user looked at the goal manager's page: its answers are no longer unread.
    public func markManagerDiscussionSeen() {
        markManagerDiscussionSeen(conversationID: nil)
    }
    public func markManagerDiscussionSeen(conversationID: String?) {
        guard let manager = view.goalManager(conversationID), let path = discussionPath(manager.id),
              var discussion = view.discussionForManager(manager.id), discussion.unseenAt != nil else { return }
        discussion.unseenAt = nil
        state[keyPath: path] = discussion
        saveUI()
    }
    /// The user looked at quick chat's page (#303): its answers are no longer unread.
    public func markQuickChatDiscussionSeen(conversationID: String? = nil) {
        guard let chat = view.quickChat(conversationID), let path = discussionPath(chat.id),
              var discussion = view.discussionForQuickChat(chat.id), discussion.unseenAt != nil else { return }
        discussion.unseenAt = nil
        state[keyPath: path] = discussion
        saveUI()
    }
    /// Takes back a message that never reached the agent.
    func removeDiscussionEntry(_ sessionID: String, entryID: String) {
        guard let path = discussionPath(sessionID), var discussion = state[keyPath: path], discussion.sessionID == sessionID else { return }
        discussion.entries.removeAll { $0.id == entryID }
        if discussion.entries.isEmpty { discussion.conversationID = nil; discussion.name = nil }
        state[keyPath: path] = discussion
        try? persist("discussion.message_not_delivered")
    }

    /// Notes who started (or steered) the session's turn: nil for the user.
    func noteDiscussionTurnTrigger(_ sessionID: String, trigger: String?) {
        guard let path = discussionPath(sessionID) else { return }
        var discussion = discussionState(sessionID, path)
        discussion.turnTrigger = trigger
        if discussion != state[keyPath: path] { state[keyPath: path] = discussion }
    }
    /// A turn `send` starts, by its caller.
    func noteDiscussionTurn(_ sessionID: String, caller: String) {
        let specific = managerTriggerOverride.removeValue(forKey: sessionID)
        guard hasDiscussion(sessionID) else { return }
        noteDiscussionTurnTrigger(sessionID, trigger: caller == "human" ? nil : specific ?? ManagerDiscussion.triggerLabel(caller: caller, sessions: state.sessions))
    }
    /// Names what the next turn ymux starts for the goal manager answers.
    func noteManagerTrigger(_ sessionID: String, _ trigger: String) {
        guard isTopManager(sessionID) else { return }
        managerTriggerOverride[sessionID] = trigger
    }
    /// "Goal “Ship it” changed", or a short list of several.
    static func goalsChangedTrigger(_ titles: [String]) -> String {
        guard titles.count > 1 else { return "Goal “\(titles.first ?? "")” changed" }
        let named = titles.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
        return "\(titles.count) goals changed: " + named + (titles.count > 3 ? "…" : "")
    }
    /// "Messages from Worker, Lead" (each sender once).
    static func messagesTrigger(_ senders: [String]) -> String {
        var seen = Set<String>()
        let names = senders.filter { seen.insert($0).inserted }
        return (names.count == 1 && senders.count == 1 ? "A message from " : "Messages from ") + names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : "")
    }

    /// The goal manager's or quick chat's final answer for the turn that just ended: the last agent
    /// message of the turn, or the last one the turn streamed when the notification
    /// carries no items.
    func recordDiscussionReply(_ sessionID: String, turn: Object, now: Date = Date()) {
        guard let path = discussionPath(sessionID), let session = state.sessions.first(where: { $0.id == sessionID }) else { return }
        var discussion = discussionState(sessionID, path)
        let id = string(turn["id"]).isEmpty ? UUID().uuidString : "turn-" + string(turn["id"])
        // A replay must neither consume the next turn's trigger nor copy an app twice.
        guard !discussion.entries.contains(where: { $0.id == id }) else { return }
        let messages = (turn["items"] as? [Object] ?? []).filter { string($0["type"]) == "agentMessage" && !AskedQuestions.isAsked($0) }
        let final = messages.last { string($0["phase"]) == "final_answer" } ?? messages.last
        let answer = final.map { string($0["text"]) } ?? discussionLastMessage[sessionID] ?? ""
        let text = Self.isCodexPolicyRefusal(turn) ? Self.codexRefusalMessage : answer.trimmingCharacters(in: .whitespacesAndNewlines)
        discussionLastMessage[sessionID] = nil
        let trigger = discussion.turnTrigger
        discussion.turnTrigger = nil
        state[keyPath: path] = discussion
        guard !text.isEmpty else { return }
        if let trigger, ["nothing new", "nothing new."].contains(text.lowercased()) {
            appendDiscussionEntry(sessionID, GoalLedgerEntry(id: id, author: "ymux", authorID: "ymux", kind: "status",
                                                            body: "\(trigger) · Nothing new.", createdAt: now))
            return
        }
        // Its apps' files are copied into the discussion's folder (#356), one namespace per answer.
        let body = InlineAppFiles.prepare(Self.clippedReply(text), directory: discussionKind(sessionID).flatMap(discussionAttachmentDirectory), namespace: UUID().uuidString)
        var entry = GoalLedgerEntry(id: id, author: session.title, authorID: sessionID, kind: trigger == nil ? "message" : "update",
                                    body: body, quotedAction: trigger, createdAt: now)
        entry.model = GoalLedgerEntry.model(of: session)
        if isTopManager(sessionID) {
            labelContextResends(&entry, for: session, turnID: turn["id"] as? String, earlier: discussion.entries[...])
        }
        appendDiscussionEntry(sessionID, entry)
    }

    /// Empties the goal manager's or quick chat's discussion when its conversation starts over.
    /// The conversation goes to Past Sessions with its attachments (#479); `before` is the session
    /// as it was in it. If it can't be saved, its messages stay here rather than being lost.
    func clearSessionDiscussion(_ before: Session) {
        guard let kind = discussionKind(before.id), let path = discussionPath(before.id) else { return }
        var discussion = discussionState(before.id, path)
        do {
            try keepConversation(discussion, kind: kind, session: before)
            discussion.entries = []; discussion.relabeledEntries = nil; discussion.conversationID = nil
            discussion.name = nil; discussion.unseenAt = nil
        } catch { errorMessage = "The cleared conversation couldn't be saved to Past Sessions, so its messages stay here: \(error.localizedDescription)" }
        discussion.turnTrigger = nil
        discussion.clears = (discussion.clears ?? 0) + 1
        state[keyPath: path] = discussion
        if let i = state.sessions.firstIndex(where: { $0.id == before.id }) {
            state.sessions[i].pendingClaudeInput = nil
            state.sessions[i].claudeInputOffer = nil
        }
        discussionLastMessage[before.id] = nil
    }

    /// Why the goal manager can't be cleared now, or nil when it can.
    public func goalManagerClearBlocker() -> String? { clearBlocker(.goalManager, before: "clearing") }
    public func goalManagerClearBlocker(conversationID: String?) -> String? { clearBlocker(.goalManager, before: "clearing", conversationID: conversationID) }
    /// Why quick chat can't be cleared now, or nil when it can (#303).
    public func quickChatClearBlocker(conversationID: String? = nil) -> String? { clearBlocker(.quickChat, before: "clearing", conversationID: conversationID) }
    /// Restoring a past session has the same rules (#479). `before` ends the reason.
    func clearBlocker(_ kind: SessionDiscussionKind, before action: String, conversationID: String? = nil) -> String? {
        tracking.access(.host)
        let session = kind == .goalManager ? view.goalManager(conversationID) : view.quickChat(conversationID)
        if let session, session.provider == .codex, externalTerminalIsOpen(session.id) { return "Close \(kind.name)'s terminal window before \(action)." }
        return view.clearBlocker(kind, busy: session.map { inFlight.contains($0.id) || switchingModels.contains($0.id) } ?? false, before: action, conversationID: conversationID)
    }

    /// Clears the goal manager: saves its conversation to Past Sessions, starts it a new one and
    /// empties its discussion, as `/clear` in its terminal does. Returns false when `requestID` already cleared it.
    @discardableResult
    public func clearGoalManager(requestID: String? = nil) async throws -> Bool {
        try await clearGoalManager(requestID: requestID, conversationID: nil)
    }
    @discardableResult
    public func clearGoalManager(requestID: String? = nil, conversationID: String?) async throws -> Bool {
        guard let manager = view.goalManager(conversationID) else { throw YmuxError.message("There's no goal manager. Set one up in ymux first.") }
        if let requestID, view.discussionForManager(manager.id)?.clearRequestIDs?.contains(requestID) == true { return false }
        if let blocker = goalManagerClearBlocker(conversationID: manager.id) { throw YmuxError.message(blocker) }
        try await startConversationOver(manager, name: "the goal manager") { self.view.discussionForManager(manager.id)?.clears ?? 0 }
        if let requestID, let path = discussionPath(manager.id), var discussion = view.discussionForManager(manager.id) {
            discussion.clearRequestIDs = Array(((discussion.clearRequestIDs ?? []) + [requestID]).suffix(ManagerDiscussion.clearRequestLimit))
            state[keyPath: path] = discussion
        }
        try persist("manager.cleared")
        return true
    }

    /// Clears quick chat (#303): saves its conversation to Past Sessions, starts the same quick
    /// chat a new one and empties its discussion, as `/clear` in its terminal does. The project
    /// and model stay.
    public func clearQuickChat() async throws { try await clearQuickChat(conversationID: nil) }

    @discardableResult public func clearQuickChat(conversationID: String?, requestID: String? = nil) async throws -> Bool {
        guard let chat = view.quickChat(conversationID) else { throw YmuxError.message("There's no quick chat to clear.") }
        if let requestID, view.discussionForQuickChat(chat.id)?.clearRequestIDs?.contains(requestID) == true { return false }
        if let blocker = quickChatClearBlocker(conversationID: chat.id) { throw YmuxError.message(blocker) }
        try await startConversationOver(chat, name: "quick chat") { self.view.discussionForQuickChat(chat.id)?.clears ?? 0 }
        if let requestID, let path = discussionPath(chat.id), var discussion = view.discussionForQuickChat(chat.id) {
            discussion.clearRequestIDs = Array(((discussion.clearRequestIDs ?? []) + [requestID]).suffix(ManagerDiscussion.clearRequestLimit))
            state[keyPath: path] = discussion
        }
        try persist("quick_chat.cleared")
        return true
    }

    /// What `/clear` in the session's terminal does, which also empties its discussion:
    /// Codex starts a new thread, and Claude Code runs `/clear` through the plugin and ymux
    /// waits for the conversation to end with reason `clear`.
    private func startConversationOver(_ session: Session, name: String, clears: () -> Int) async throws {
        let clearsBefore = clears()
        // Before the provider clears, so that one that can't be saved isn't cleared (#479).
        try keepCurrentConversation(session.id)
        switch session.provider {
        case .codex:
            _ = try await replaceTerminalThread(session.id, method: "thread/start", params: [:])
            // The terminal still shows the old conversation; it reopens on the new one.
            terminals?.stop(session.id); terminalRelays.removeValue(forKey: session.id)?.stop()
        case .agy:
            // A new TUI receives its UUID only on first input. Keep the old
            // conversation in Past Sessions and never issue a destructive CLI command.
            guard let i = state.sessions.firstIndex(where: { $0.id == session.id }) else { return }
            resetAgentProcess(session.id)
            clearSessionDiscussion(session)
            followClaudeThread(i, to: "agy-new-" + session.id)
            forgetContext(i)
            state.sessions[i].claudeHeldContext = nil
            state.sessions[i].intent = ""; state.sessions[i].latestOutput = ""
            state.sessions[i].lastOutcome = ""; state.sessions[i].reportedTurnStatus = nil
            state.sessions[i].hibernatedAt = nil
            state.sessions[i].revision += 1
        case .claude, .pi:
            try await wake(session.id, for: .user)
            try await ensureTerminalCLI(session.id)
            _ = try await claudeCommand(session.id, operation: "clear", fields: ["threadId": session.threadID], timeout: 30)
            let deadline = Date().addingTimeInterval(15)
            while clears() == clearsBefore, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
            guard clears() != clearsBefore else { throw YmuxError.message("\(session.provider.title) didn't confirm the clear. Check \(name)'s terminal.") }
        }
    }

    /// A line in quick chat's discussion when its model changes (#303), so it's clear which
    /// model gave the answers after it. It isn't an answer, so it doesn't make the page unread.
    func noteQuickChatModelChange(_ id: String, now: Date = Date()) {
        guard view.quickChat(id) != nil, let choice = state.sessions.first(where: { $0.id == id })?.modelChoice else { return }
        guard appendDiscussionEntry(id, GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: "Switched to " + choice.shortLabel, createdAt: now)) else { return }
        try? persist("quick_chat.model_noted")
    }
}

extension WorkspaceView {
    /// Why the goal manager can't be cleared now (the rules of `/clear` in its terminal),
    /// or nil. `busy`: a dispatch or model change is under way.
    public func goalManagerClearBlocker(busy: Bool = false) -> String? {
        clearBlocker(.goalManager, busy: busy)
    }
    /// Why quick chat can't be cleared now (#303), with the same rules.
    public func quickChatClearBlocker(busy: Bool = false) -> String? {
        clearBlocker(.quickChat, busy: busy)
    }
    func clearBlocker(_ kind: SessionDiscussionKind, busy: Bool, before action: String = "clearing", conversationID: String? = nil) -> String? {
        guard let session = kind == .goalManager ? goalManager(conversationID) : quickChat(conversationID) else { return kind == .goalManager ? "There's no goal manager." : "There's no quick chat to clear." }
        let name = kind.name, subject = name.prefix(1).uppercased() + name.dropFirst()
        if session.isNewManagerConversation { return "This conversation is empty." }
        if session.activeTurn != nil || session.activity == "Running" { return "\(subject) is working. Wait for it to finish, or stop it, before \(action)." }
        if isHeldUp(session.id) { return "\(subject) is waiting for your answer." }
        if busy { return "Wait for \(name)'s pending action to finish." }
        if session.activity != "Idle" { return "\(subject) isn't connected. Wait for it to reconnect." }
        if !canStartWork(provider: session.provider) { return "\(session.provider.title) isn't connected. Wait for it to reconnect." }
        return nil
    }
}
