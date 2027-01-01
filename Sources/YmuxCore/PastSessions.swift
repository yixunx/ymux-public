import Foundation
import YmuxProtocol

/// Past sessions (#479): the goal manager's and quick chat's earlier conversations, which the
/// Past Sessions tab lists, searches, shows, restores and deletes.
///
/// A conversation is saved whenever another one takes its place: Clear, `/clear` in the
/// terminal, the phone's Clear, a restore, a change of quick chat's project, and another session
/// becoming the goal manager. It's written to `PastSessionStore` before the discussion is
/// emptied, so a crash in between leaves it in both places, under the same ID, and not in none.
///
/// Restoring gives the current session the old conversation's thread and everything ymux knew
/// about it, and puts its messages back. The saved copy stays in the store, hidden while its
/// conversation is the current one, and the next save replaces it.
extension Notification.Name {
    /// A coordinator's saved conversations changed; posted on the main thread with it as the object.
    public static let pastSessionsChanged = Notification.Name("dev.yixunx.ymux.past-sessions-changed")
}

extension SessionDiscussionKind {
    var discussion: WritableKeyPath<Snapshot, ManagerDiscussion?> { self == .goalManager ? \.managerDiscussion : \.quickChatDiscussion }
    /// In a sentence: "Wait for the goal manager to finish".
    public var name: String { self == .goalManager ? "the goal manager" : "quick chat" }
}

@MainActor extension Coordinator {
    private func currentSession(_ kind: SessionDiscussionKind) -> Session? { kind == .goalManager ? topManager : view.quickChat }
    private func openDiscussions(_ kind: SessionDiscussionKind) -> [ManagerDiscussion] {
        if kind == .goalManager { return view.goalManagers.compactMap { view.discussionForManager($0.id) } }
        return view.quickChats.compactMap { view.discussionForQuickChat($0.id) }
    }
    private func replaceableSession(_ kind: SessionDiscussionKind) -> Session? {
        if kind == .quickChat {
            guard view.quickChats.count == 1, let chat = view.quickChat, view.quickChatIsEmpty(chat) else { return nil }
            return chat
        }
        guard let manager = topManager, view.goalManagers.count == 1, view.managerIsEmpty(manager) else { return nil }
        return manager
    }
    func pastSessionsChanged() { NotificationCenter.default.post(name: .pastSessionsChanged, object: self) }

    // MARK: Saving

    /// Saves `discussion` as a conversation of `session`, as it was while it had it. Returns false
    /// when there's nothing to keep: no messages.
    @discardableResult
    func keepConversation(_ discussion: ManagerDiscussion, kind: SessionDiscussionKind, session: Session?) throws -> Bool {
        guard let id = discussion.conversation, PastSession.hasMessages(discussion.entries) else { return false }
        var saved = session
        // Its own conversation only: the list of earlier ones grows with every Clear.
        saved?.previousThreadIDs = nil
        var past = PastSession.describing(discussion.entries, id: id, kind: kind, session: session, sessionID: discussion.sessionID,
                                          projectName: projects.first { $0.id == session?.projectID }?.name)
        if let name = discussion.name { past.title = name }
        past.bytes = attachmentBytes(discussion.entries, kind: kind)
        try pastSessions.save(past, binding: PastSessionBinding(session: saved, relabeledEntries: discussion.relabeledEntries), entries: discussion.entries)
        pastSessionsChanged()
        return true
    }
    /// Saves the conversation that's about to be replaced. Called before the provider starts
    /// another one, so when it can't be saved, nothing is cleared.
    func keepCurrentConversation(_ sessionID: String) throws {
        guard let kind = discussionKind(sessionID), let path = discussionPath(sessionID), let discussion = state[keyPath: path], discussion.sessionID == sessionID else { return }
        do { try keepConversation(discussion, kind: kind, session: state.sessions.first { $0.id == sessionID }) }
        catch { throw YmuxError.message("This conversation couldn't be saved to Past Sessions, so it wasn't replaced: \(error.localizedDescription)") }
    }
    /// Saves a discussion whose session isn't the goal manager or quick chat any more.
    private func keepReplacedConversation(_ kind: SessionDiscussionKind) {
        guard let discussion = state[keyPath: kind.discussion], discussion.sessionID != currentSession(kind)?.id else { return }
        do { try keepConversation(discussion, kind: kind, session: state.sessions.first { $0.id == discussion.sessionID }) }
        catch { errorMessage = "An earlier conversation couldn't be saved to Past Sessions: \(error.localizedDescription)" }
    }
    /// The discussion `sessionID` starts with when it takes over from another session: the saved
    /// one of the conversation it's in, if there is one, else an empty one.
    func takeOverDiscussion(_ sessionID: String, _ kind: SessionDiscussionKind) -> ManagerDiscussion {
        keepReplacedConversation(kind)
        var discussion = ManagerDiscussion(sessionID: sessionID)
        if let thread = state.sessions.first(where: { $0.id == sessionID })?.threadID, !thread.isEmpty,
           let earlier = (try? pastSessions.sessions(kind))?.first(where: { $0.sessionID == sessionID && $0.threadID == thread && $0.fromTranscript != true }),
           let saved = try? pastSessions.session(earlier.id) {
            discussion.entries = saved.entries; discussion.conversationID = earlier.id; discussion.relabeledEntries = saved.binding.relabeledEntries
        }
        state[keyPath: discussionPath(sessionID) ?? kind.discussion] = discussion
        return discussion
    }
    private func attachmentBytes(_ entries: [GoalLedgerEntry], kind: SessionDiscussionKind) -> Int {
        guard let directory = discussionAttachmentDirectory(kind) else { return 0 }
        return Set(entries.flatMap { Self.linkedFiles($0.body, directory: directory) }).reduce(0) { total, path in
            total + ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0)
        }
    }
    /// The files in the discussion folder that `body` links, or shows as apps.
    nonisolated static func linkedFiles(_ body: String, directory: URL) -> [String] {
        guard body.contains("assets/") else { return [] }
        return LedgerMarkdown.attachmentPaths(in: body, directory: directory).map(\.path)
            + InlineApp.snapshots(in: body).compactMap { InlineAppFiles.file($0, directory: directory)?.path }
    }

    // MARK: Reading

    /// The saved conversations, newest first, without the current one.
    public func pastSessions(_ kind: SessionDiscussionKind) async throws -> [PastSession] {
        keepReplacedConversation(kind)
        let all = try await pastSessions.background { try $0.sessions(kind) }
        let current = Set(openDiscussions(kind).compactMap(\.conversation))
        return all.filter { !current.contains($0.id) }
    }
    public func searchPastSessions(_ kind: SessionDiscussionKind, query: String) async throws -> [PastSessionMatch] {
        let store = pastSessions
        let search = Task.detached(priority: .userInitiated) { try store.search(kind, query: query, isCancelled: { Task.isCancelled }) }
        let found = try await withTaskCancellationHandler { try await search.value } onCancel: { search.cancel() }
        let current = Set(openDiscussions(kind).compactMap(\.conversation))
        return found.filter { !current.contains($0.id) }
    }
    /// Its messages, for reading. The apps in them can load while it's the last one read.
    public func pastSessionEntries(_ id: String) async throws -> [GoalLedgerEntry] {
        let entries = try await pastSessions.background { try $0.entries(id) }
        readPastEntries = entries.filter { $0.deletedAt == nil && InlineApp.mayContainBlock($0.body) }
        return entries
    }

    // MARK: Restoring

    /// Why no conversation can be restored now, or nil: the rules of Clear. Without a quick chat
    /// one is made, so there's nothing to wait for.
    public func restoreBlocker(_ kind: SessionDiscussionKind) -> String? {
        if kind == .goalManager {
            guard topManager != nil else { return "There's no goal manager." }
            if replaceableSession(kind)?.isNewManagerConversation != false { return nil }
        }
        if kind == .quickChat, replaceableSession(kind) == nil { return nil }
        return clearBlocker(kind, before: "restoring")
    }
    /// Why this conversation can't be continued, or nil when it can. It can still be read.
    public func restoreProblem(_ past: PastSession) async -> String? {
        do {
            guard let saved = try await pastSessions.background({ store in try store.session(past.id).map { SavedConversation(session: $0.session, binding: $0.binding, entries: $0.entries) } }) else { return "It was deleted." }
            _ = try await restorePlan(saved)
            return nil
        } catch { return error.localizedDescription }
    }

    /// Makes a saved conversation the current one, which is saved first. The agent continues the
    /// provider's own conversation, on the model it had if that can still be used. When anything
    /// fails, the current conversation stays as it was.
    public func restorePastSession(_ id: String) async throws {
        guard restoringPastSession == nil else { throw YmuxError.message("Wait for the other conversation to be restored.") }
        restoringPastSession = id; defer { restoringPastSession = nil }
        guard let saved = try await pastSessions.background({ store in try store.session(id).map { SavedConversation(session: $0.session, binding: $0.binding, entries: $0.entries) } }) else {
            throw YmuxError.message("This conversation was deleted.")
        }
        let kind = saved.session.kind
        if let blocker = restoreBlocker(kind) { throw YmuxError.message(blocker) }
        let plan = try await restorePlan(saved)
        // Looking for the conversation took a moment: check again, and from here nothing else starts.
        if let blocker = restoreBlocker(kind) { throw YmuxError.message(blocker) }
        let replaced = replaceableSession(kind)
        if kind == .goalManager, let replaced, plan.target.id != replaced.id { throw YmuxError.message("The open conversations changed. Try again.") }
        let held = Set([replaced?.id, plan.target.id].compactMap { $0 })
        guard held.allSatisfy({ !switchingModels.contains($0) && !inFlight.contains($0) }) else { throw YmuxError.message("Wait for \(kind.name)'s pending action to finish.") }
        switchingModels.formUnion(held); held.forEach(beginWork)
        defer { switchingModels.subtract(held); held.forEach(endWork) }
        if let replaced { try keepCurrentConversation(replaced.id) }

        var target = plan.target
        let previousThread = target.threadID, previousProvider = target.provider
        // The agent is in this conversation already, as when only its discussion was replaced.
        let sameConversation = target.id == replaced?.id && previousThread == saved.session.threadID
        if !sameConversation { target.take(plan.conversation, choice: plan.choice) }
        target.archived = false; target.hibernatedAt = nil; target.updatedAt = Date()
        var opened: Object?
        if !sameConversation, plan.choice.provider == .codex {
            // Nothing has changed yet, so a conversation Codex can't open leaves everything as it was.
            if plan.startsOver {
                opened = try await startThread(target)
                target.threadID = string(object(opened?["thread"])["id"])
                target.reviewToolRevision = Self.reviewToolRevision
            } else { opened = try await resumeWithRecentTurns(target) }
            guard !target.threadID.isEmpty, string(object(opened?["thread"])["id"]) == target.threadID else { throw YmuxError.message("Codex opened a different conversation") }
        } else if !sameConversation, plan.startsOver {
            target.threadID = target.provider == .agy ? "agy-new-" + target.id : UUID().uuidString.lowercased()
        }

        // Awaiting Codex let other work in; the current conversation must be the one that was saved.
        guard replaceableSession(kind)?.id == replaced?.id, replaceableSession(kind)?.threadID == replaced?.threadID,
              replaceableSession(kind)?.activeTurn == nil, kind != .goalManager || topManager != nil else {
            if opened != nil { releaseThread(target.threadID) }
            throw YmuxError.message("\(kind == .goalManager ? "The goal manager" : "Quick chat") changed while the conversation was being restored. Try again.")
        }
        let destination: WritableKeyPath<Snapshot, ManagerDiscussion?>
        if kind == .goalManager && replaced == nil { destination = \.[additionalManager: target.id] }
        else if kind == .quickChat && replaced == nil && view.quickChat != nil { destination = \.[additionalChat: target.id] }
        else { destination = kind.discussion }
        let before = RestoreRollback(sessions: state.sessions.filter { held.contains($0.id) || $0.id == plan.holder }, targetID: target.id, path: destination,
                                     discussion: state[keyPath: destination], quickChatProjectID: state.settings.quickChatProjectID)
        do {
            if let holder = plan.holder, let i = state.sessions.firstIndex(where: { $0.id == holder }) {
                // An archived session had it. A conversation has one owner.
                state.sessions[i].previousThreadIDs = (state.sessions[i].previousThreadIDs ?? []) + [state.sessions[i].threadID]
                state.sessions[i].threadID = ""
            }
            if kind == .quickChat {
                if let replaced, replaced.id != target.id { retireQuickChat(replaced.id) }
                target.quickChat = true; target.title = "Quick chat"; target.replacedQuickChat = nil; target.goalArchiveRevision = nil
                state.settings.quickChatProjectID = target.projectID
            }
            if kind == .goalManager { target.managerLastUsedAt = Date() }
            if let i = state.sessions.firstIndex(where: { $0.id == target.id }) { state.sessions[i] = target } else { state.sessions.append(target) }
            var discussion = ManagerDiscussion(sessionID: target.id)
            discussion.name = saved.session.title
            discussion.conversationID = saved.session.id; discussion.entries = saved.entries; discussion.relabeledEntries = saved.binding.relabeledEntries
            discussion.clears = (before.discussion?.clears ?? 0) + 1; discussion.clearRequestIDs = before.discussion?.clearRequestIDs
            if let note = plan.note { discussion.entries.append(GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: note)) }
            state[keyPath: destination] = discussion
            discussionLastMessage[target.id] = nil
            try persist("past_session.restoring")
            if !sameConversation {
                resetAgentProcess(target.id)
                if let opened, plan.choice.provider == .codex { deferredThreads.remove(target.id); startAskedCatchUp(target.id, again: true); applyThread(object(opened["thread"]), sessionID: target.id) }
                else if plan.choice.provider == .agy { _ = try await ensureAgyACP(target.id) }
                else { try await ensureTerminalCLI(target.id) }
            }
            // Don't touch PROJECT.md until the provider is ready. A failed launch leaves
            // even a manually edited archive status intact.
            try persist("past_session.restored", unarchiving: kind == .quickChat ? [target.projectID] : [])
        } catch {
            undoRestore(before, stopping: !sameConversation)
            if opened != nil { releaseThread(target.threadID) }
            throw error
        }
        if previousProvider == .codex, previousThread != target.threadID { releaseThread(previousThread) }
        pastSessionsChanged()
        if kind == .quickChat { cleanupReplacedQuickChats() }
    }

    /// What a restore would change, from checks that change nothing.
    private struct RestorePlan {
        /// The session that gets the conversation: the goal manager, or the quick chat of its
        /// project (a new one if the conversation's own is gone).
        var target: Session
        /// The session as it was saved.
        var conversation: Session
        var choice: ModelChoice
        /// Says in the discussion that the model is another one.
        var note: String?
        /// An archived session that still has the thread.
        var holder: String?
        /// The provider has nothing to resume because the conversation had just been handed to it
        /// and nothing was asked yet: it starts with that handoff again.
        var startsOver = false
    }
    private struct SavedConversation: @unchecked Sendable {
        var session: PastSession, binding: PastSessionBinding, entries: [GoalLedgerEntry]
    }
    private struct RestoreRollback {
        var sessions: [Session], targetID: String, path: WritableKeyPath<Snapshot, ManagerDiscussion?>
        var discussion: ManagerDiscussion?, quickChatProjectID: String?
    }

    private func restorePlan(_ saved: SavedConversation) async throws -> RestorePlan {
        let past = saved.session
        guard let conversation = saved.binding.session, !past.threadID.isEmpty else { throw YmuxError.message("ymux has only its messages, not the conversation to continue.") }
        if openDiscussions(past.kind).contains(where: { $0.conversation == past.id }) {
            throw YmuxError.message("This conversation is already open.")
        }
        let target = try restoreTarget(past, conversation)
        var plan = RestorePlan(target: target, conversation: conversation, choice: try restoreChoice(conversation, target: target))
        if let model = conversation.modelChoice?.model, !model.isEmpty, model != plan.choice.model { plan.note = "Restored on " + plan.choice.shortLabel }
        if let holder = state.sessions.first(where: { $0.id != target.id && !$0.isHistoryOnly && $0.threadID == past.threadID }) {
            guard holder.archived else { throw YmuxError.message("“\(holder.title)” is using this conversation.") }
            plan.holder = holder.id
        }
        guard target.threadID != past.threadID || target.archived || target.id != currentSession(past.kind)?.id else { return plan }
        guard canStartWork(provider: past.provider) else { throw YmuxError.message(providerProblem(past.provider) ?? "\(past.provider.title) isn't connected. Wait for it to reconnect.") }
        guard try await !conversationExists(past, conversation) else { return plan }
        guard conversation.handoffContext != nil, conversation.reportedTurnID == nil else { throw YmuxError.message("\(past.provider.title) no longer has this conversation.") }
        plan.startsOver = true
        return plan
    }
    private func restoreTarget(_ past: PastSession, _ conversation: Session) throws -> Session {
        if past.kind == .goalManager {
            guard let manager = topManager else { throw YmuxError.message("There's no goal manager.") }
            // Claude Code and Pi open a conversation only from the folder it was in.
            guard past.provider == .codex || manager.workspace == conversation.workspace else {
                throw YmuxError.message("It ran in another project (\(past.projectName)) than the goal manager does now.")
            }
            if let empty = replaceableSession(.goalManager) { return empty }
            var target = blankManager(like: manager)
            // Old transcripts may lack the effort. Keep the same restore fallback as a single row.
            target.modelChoice = manager.modelChoice
            return target
        }
        guard let project = projects.first(where: { $0.id == past.projectID }), FileManager.default.fileExists(atPath: conversation.workspace) else {
            throw YmuxError.message("Its project (\(past.projectName)) no longer exists.")
        }
        if let chat = replaceableSession(.quickChat), chat.projectID == project.id, chat.workspace == conversation.workspace { return chat }
        if view.quickChat == nil, let original = state.sessions.first(where: { $0.id == past.sessionID }), original.isStandalone, !original.isSideChat, !original.isHistoryOnly,
           original.projectID == project.id, original.workspace == conversation.workspace {
            guard original.activeTurn == nil, original.activity != "Running", !isHeldUp(original.id) else {
                throw YmuxError.message("“\(original.title)” is still working. Wait for it to finish, or stop it.")
            }
            return original
        }
        var session = Session(projectID: project.id, title: "Quick chat", workspace: conversation.workspace)
        session.standalone = true; session.quickChat = true; session.modelChoice = conversation.modelChoice
        return session
    }
    /// The conversation's own model while it's enabled. Otherwise another of the same provider,
    /// which is the only one that can continue it: the current one, or the usual one.
    private func restoreChoice(_ conversation: Session, target: Session) throws -> ModelChoice {
        let enabled = availableModelChoices.filter { $0.provider == conversation.provider }, current = target.modelChoice
        if let own = conversation.modelChoice, !own.model.isEmpty {
            if enabled.contains(own) { return own }
            // The same model at another effort, when its own is gone or wasn't known.
            let same = enabled.filter { $0.model == own.model }
            if let current, same.contains(current) { return current }
            let usual = (state.settings.modelCatalog ?? []).first { $0.provider == own.provider && $0.model == own.model }?.defaultEffort
            if let choice = same.first(where: { $0.effort == usual }) ?? same.first { return choice }
        }
        if let current, enabled.contains(current) { return current }
        if let usual = try? resolveModel(nil), enabled.contains(usual) { return usual }
        guard let first = enabled.first else { throw YmuxError.message("\(conversation.provider.title) has no enabled model. Turn one on in Settings → Models.") }
        return first
    }
    /// Whether the provider still has the conversation. Claude Code deletes old ones.
    private func conversationExists(_ past: PastSession, _ conversation: Session) async throws -> Bool {
        let thread = past.threadID, workspace = conversation.workspace
        switch past.provider {
        case .agy:
            // ACP `session/load` opens the saved conversation by its UUID.
            return UUID(uuidString: thread) != nil
        case .claude:
            let projects = claudeProjectsDirectory
            return await Task.detached {
                Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects).map { Self.claudeTranscriptHasConversation($0) } ?? false
            }.value
        case .pi:
            let location = piSessionLocation, reported = conversation.piSessionFile
            return await Task.detached { PiNativeSession.find(thread, cwd: workspace, location: location, reported: reported) != nil }.value
        case .codex:
            do { return string(object(try await client.call("thread/read", ["threadId": thread, "includeTurns": false])["thread"])["id"]) == thread }
            catch { guard client.connected, !error.localizedDescription.contains("timed out") else { throw error }; return false }
        }
    }
    /// Ends the agent's process and forgets what was connected to it, before it continues another conversation.
    func resetAgentProcess(_ id: String) {
        parkingTerminals.insert(id); terminals?.stop(id); parkingTerminals.remove(id)
        closeAgyACP(id); agySessionRules[id] = nil; claudeAwaitingHeartbeat.remove(id)
        terminalRelays.removeValue(forKey: id)?.stop()
        claudeReady.remove(id); claudeHeartbeats[id] = nil; claudeCheckpoints[id] = nil
        claudePlugins[id] = nil; claudeCommands[id] = nil; claudeBackgroundTasks[id] = nil; claudeBackgroundTaskIDs[id] = nil; claudeQueued[id] = nil
        claudeSkippedHooks[id] = nil; claudeWorkReports[id] = nil; claudePluginFeatures[id] = nil; clearClaudeTurnStarting(id); forgetClaudeDialogs(id)
        claudeStartProblems[id] = nil; claudeLaunchFailures[id] = nil; claudeNotConnected.remove(id)
        contextDuringTurn[id] = nil; outputBeforeTurn[id] = nil; pendingOutput[id] = nil; compactionTurns[id] = nil
        lostConversationIDs.remove(id)
    }
    private func undoRestore(_ before: RestoreRollback, stopping: Bool) {
        if stopping { resetAgentProcess(before.targetID) }
        for session in before.sessions { if let i = state.sessions.firstIndex(where: { $0.id == session.id }) { state.sessions[i] = session } }
        if !before.sessions.contains(where: { $0.id == before.targetID }) { state.sessions.removeAll { $0.id == before.targetID } }
        state[keyPath: before.path] = before.discussion
        state.settings.quickChatProjectID = before.quickChatProjectID
        do { try persist("past_session.restore_failed") } catch { errorMessage = error.localizedDescription }
    }

    // MARK: Deleting

    /// Deletes saved conversations for good, with the files only they link. The provider's own
    /// history isn't touched.
    public func deletePastSessions(_ ids: [String], kind: SessionDiscussionKind) async throws {
        let open = Set(openDiscussions(kind).compactMap(\.conversation))
        guard !ids.contains(where: { $0 == restoringPastSession || open.contains($0) }) else { throw YmuxError.message("This conversation is in use.") }
        guard let directory = discussionAttachmentDirectory(kind) else { return }
        let deleted = try await pastSessions.background { try $0.delete(ids) }
        pastSessionsChanged()
        let saved = try await pastSessions.background { store in Set(try store.linkingBodies(kind).flatMap { Self.linkedFiles($0, directory: directory) }) }
        // Read after the wait: a conversation restored meanwhile may link them again.
        let current = Set(openDiscussions(kind).flatMap(\.entries).flatMap { Self.linkedFiles($0.body, directory: directory) })
        Self.removeDiscussionFiles(deleted, directory: directory, keeping: saved.union(current))
    }
}

extension Session {
    /// Takes over the conversation `other` had. What the session is (its ID, role, place) stays.
    mutating func take(_ other: Session, choice: ModelChoice) {
        previousThreadIDs = (previousThreadIDs ?? []).filter { $0 != other.threadID } + (threadID.isEmpty || threadID == other.threadID ? [] : [threadID])
        threadID = other.threadID; threadStartedAt = other.threadStartedAt; toolCatalogVersion = other.toolCatalogVersion; reviewToolRevision = other.reviewToolRevision
        modelChoice = choice; lastModelUsed = other.lastModelUsed
        context = other.context; replacedReason = nil
        conversationHistory = other.conversationHistory; handoffContext = other.handoffContext; piSessionFile = other.piSessionFile
        claudeHeldContext = other.claudeHeldContext; contextHistory = other.contextHistory; claudeCompaction = other.claudeCompaction
        claudeTurnPrompt = other.claudeTurnPrompt; claudePermissionMode = other.claudePermissionMode; claudeQuietSincePrompt = other.claudeQuietSincePrompt
        claudeWork = other.claudeWork; seenDiscussion = other.seenDiscussion; seenReview = other.seenReview; readGuides = other.readGuides; deniedCalls = other.deniedCalls
        askedQuestions = other.askedQuestions; askedProgress = other.askedProgress
        selfStartedTurnID = other.selfStartedTurnID; reportedTurnID = other.reportedTurnID; reportedTurnStatus = other.reportedTurnStatus
        intent = other.intent; latestOutput = other.latestOutput; lastOutcome = other.lastOutcome
        activeTurn = nil; activity = "Idle"; unread = false; terminalPID = nil; revision += 1
    }
}

extension PastSession {
    /// Whether there's anything to keep: a message, not only ymux's own lines ("Switched to…").
    static func hasMessages(_ entries: [GoalLedgerEntry]) -> Bool { entries.contains(where: isMessage) }
    private static func isMessage(_ entry: GoalLedgerEntry) -> Bool { entry.deletedAt == nil && entry.kind != "status" }

    static func describing(_ entries: [GoalLedgerEntry], id: String, kind: SessionDiscussionKind, session: Session?, sessionID: String, projectName: String?) -> PastSession {
        let messages = entries.filter(isMessage), projectID = session?.projectID ?? ""
        let name = projectName ?? (projectID.isEmpty ? "" : URL(fileURLWithPath: projectID).lastPathComponent)
        return PastSession(id: id, kind: kind, sessionID: sessionID, threadID: session?.threadID ?? "", provider: session?.provider ?? .codex, model: session?.modelChoice,
                           title: title(messages), projectID: projectID, projectName: name,
                           startedAt: messages.first?.createdAt ?? Date(), lastUsedAt: messages.last?.createdAt ?? Date(), messages: messages.count)
    }
    /// The user's first words, as the discussion shows them; what started it when the user said nothing.
    static func title(_ messages: [GoalLedgerEntry]) -> String {
        let asked = messages.lazy.filter { $0.authorID == "human" }.compactMap { line($0.body) }.first
        return asked ?? messages.first?.quotedAction ?? messages.lazy.compactMap { line($0.body) }.first ?? "Conversation"
    }
    private static func line(_ body: String) -> String? {
        for case .markdown(let text) in InlineApp.segments(body) {
            for line in text.split(whereSeparator: \.isNewline) {
                // Pictures say nothing here, and neither do a heading's, quote's or list item's marks.
                let words = line.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"^\s*(#{1,6}\s+|>\s*|[-*+]\s+|\d+[.)]\s+|```\S*\s*$)+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                guard words.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                #if canImport(Darwin)
                let plain = LedgerMarkdown.plainInline(words).trimmingCharacters(in: .whitespaces)
                #else  // Foundation there has no Markdown parser, so `plainInline` returns the source.
                let plain = words.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"(\*\*|`)([^*`]+)\1"#, with: "$2", options: .regularExpression)
                #endif
                return plain.count > 160 ? String(plain.prefix(160)) + "…" : plain
            }
        }
        return nil
    }
}
