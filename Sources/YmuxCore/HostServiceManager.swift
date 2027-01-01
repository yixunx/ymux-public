import Foundation
import YmuxProtocol

/// The goal manager's discussion over the host API (feature `managerDiscussion`, #280).
extension HostService {
    private func managerState(_ manager: Session) -> HostAPI.ManagerState {
        let phase = model.view.phase(of: manager)
        let requests = withheldFeatures.contains(HostAPI.Feature.nativeApprovals.rawValue) ? [] : wirePendingRequests(sessionIDs: [manager.id])
        let discussion = model.view.discussionForManager(manager.id)
        return HostAPI.ManagerState(sessionID: manager.id, title: model.view.agentName(manager), provider: manager.provider.rawValue, model: manager.modelChoice?.model,
                                    phase: Self.name(phase), phaseTitle: manager.isNewManagerConversation ? "Not started" : phase.title, running: manager.activeTurn != nil,
                                    clearBlocker: model.goalManagerClearBlocker(conversationID: manager.id), clears: discussion?.clears ?? 0, total: discussion?.entries.count ?? 0,
                                    inboxCount: model.view.managerInboxMessages(for: manager.id).count, description: model.view.managerDescription(manager.id),
                                    pendingRequests: requests.isEmpty ? nil : requests)
    }

    private func quickChatState(_ chat: Session) -> HostAPI.ManagerState {
        let phase = model.view.phase(of: chat)
        let requests = withheldFeatures.contains(HostAPI.Feature.nativeApprovals.rawValue) ? [] : wirePendingRequests(sessionIDs: [chat.id])
        let discussion = model.view.discussionForQuickChat(chat.id)
        var state = HostAPI.ManagerState(sessionID: chat.id, title: chat.title, provider: chat.provider.rawValue, model: chat.modelChoice?.model,
                                        phase: Self.name(phase), phaseTitle: phase.title, running: chat.activeTurn != nil || model.view.hasBackgroundWork(chat),
                                        clearBlocker: model.quickChatClearBlocker(conversationID: chat.id), clears: discussion?.clears ?? 0,
                                        total: discussion?.entries.count ?? 0, description: model.view.quickChatDescription(chat.id),
                                        pendingRequests: requests.isEmpty ? nil : requests)
        state.projectID = chat.projectID
        state.unseenAt = discussion?.unseenAt
        state.lastEntryID = discussion?.entries.last?.id
        return state
    }

    func quickChatStates() -> [HostAPI.ManagerState] { model.view.quickChats.map(quickChatState) }

    func editQuickChat(_ p: HostAPI.QuickChatEdit) async throws -> HostAPI.CommandResult {
        guard let chat = model.view.quickChat(p.conversationID) else { throw HostAPI.Failure(.notFound, "That quick chat is closed.") }
        switch p.action {
        case .seen: model.markQuickChatDiscussionSeen(conversationID: chat.id)
        case .rename: try await model.renameQuickChatConversation(chat.id, name: p.name ?? "")
        case .model:
            guard let choice = HostWorkspaceMapping.choice(p.model) else { throw HostAPI.Failure(.badRequest, "Choose a model.") }
            try await model.setQuickChatModel(choice, conversationID: chat.id)
        }
        return HostAPI.CommandResult(outcome: p.action.rawValue, duplicate: false)
    }

    func managerState() -> HostAPI.ManagerState? { model.topManager.map(managerState) }

    func managerStates() -> [HostAPI.ManagerState] { model.view.goalManagers.map(managerState) }

    func managerResult(_ id: String?, quick: Bool = false) throws -> HostAPI.ManagerResult {
        if quick {
            guard let id, let chat = model.view.quickChat(id) else { throw HostAPI.Failure(.notFound, "That quick chat is closed.") }
            return HostAPI.ManagerResult(revision: revision, manager: quickChatState(chat))
        }
        let manager = model.view.goalManager(id)
        if manager == nil, id != nil { throw HostAPI.Failure(.notFound, "That conversation is closed.") }
        return HostAPI.ManagerResult(revision: revision, manager: manager.map(managerState))
    }

    /// The same request can arrive twice during an interrupt. Return the same result, even
    /// for a targetless close after the oldest manager has changed.
    func managerMutation(_ p: HostAPI.ManagerMutation, close: Bool, quick: Bool = false) async throws -> HostAPI.ManagerResult {
        let id = try requestID(p.requestID)
        let op = (quick ? "quick:" : "manager:") + (close ? "close:" + (p.conversationID ?? "") : "new:" + (p.projectID ?? ""))
        if let previous = managerMutations[id] {
            guard previous.operation == op else { throw HostAPI.Failure(.requestConflict, "requestID already used") }
            return try await previous.result.value
        }
        let task = Task { @MainActor in
            let selected: String
            if quick {
                if close {
                    guard let id = p.conversationID, model.view.quickChat(id) != nil else { throw HostAPI.Failure(.notFound, "That quick chat is closed.") }
                    selected = try await model.closeQuickChatConversation(id)
                } else { selected = try await model.newQuickChatConversation(projectID: p.projectID) }
            } else if close {
                guard let manager = model.view.goalManager(p.conversationID) else { throw HostAPI.Failure(.notFound, "That conversation is closed.") }
                selected = try await model.closeManagerConversation(manager.id)
            } else {
                selected = try model.newManagerConversation()
            }
            return try managerResult(selected, quick: quick)
        }
        managerMutations[id] = (op, task)
        managerMutationOrder.append(id)
        if managerMutationOrder.count > 128 { managerMutations[managerMutationOrder.removeFirst()] = nil }
        return try await task.value
    }

    /// Newest first; `before` pages back, as `goal.discussion` does.
    func managerDiscussion(_ query: HostAPI.ManagerDiscussionQuery, quick: Bool = false) throws -> HostAPI.ManagerDiscussion {
        let manager = try managerResult(query.conversationID, quick: quick).manager
        let entries = manager.flatMap { (quick ? model.view.discussionForQuickChat($0.sessionID) : model.view.discussionForManager($0.sessionID))?.entries } ?? []
        let size = max(1, min(Self.discussionPageLimit, query.limit ?? 20))
        let end: Int
        if let before = query.before {
            guard let index = entries.firstIndex(where: { $0.id == before }) else { throw HostAPI.Failure(.badCursor, "Unknown cursor; read the newest page again") }
            end = index
        } else { end = entries.count }
        let start = max(0, end - size)
        return HostAPI.ManagerDiscussion(revision: revision, sessionID: manager?.sessionID ?? "", clears: manager?.clears ?? 0,
                                         entries: entries[start..<end].reversed().map(Self.wireEntry), before: start > 0 ? entries[start].id : nil, total: entries.count)
    }

    /// The Mac page's path (`messageGoalManager`); the request ID becomes the entry's ID,
    /// so a resent request finds its message and does nothing. Its images (feature
    /// `manager.attachments`, #325) are stored in the goal manager's attachment folder, as a
    /// paste on its page is, and linked under the text; the manager gets their paths. If the
    /// message is refused, they're removed again. A repeat finds its entry before storing anything.
    func messageManager(_ p: HostAPI.ManagerMessage, quick: Bool = false) async throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        let workspace = model.view
        for manager in (quick ? workspace.quickChats : workspace.goalManagers) {
            guard let earlier = (quick ? workspace.discussionForQuickChat(manager.id) : workspace.discussionForManager(manager.id))?.entries.first(where: { $0.id == id }) else { continue }
            guard earlier.authorID == "human" else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
            return HostAPI.CommandResult(outcome: "sent", duplicate: true, entryID: id)
        }
        if model.state.closedManagerMessageIDs?.contains(id) == true {
            return HostAPI.CommandResult(outcome: "sent", duplicate: true, entryID: id)
        }
        guard let manager = quick ? p.conversationID.flatMap(workspace.quickChat) : workspace.goalManager(p.conversationID) else { throw HostAPI.Failure(.notFound, "That conversation is closed.") }
        @MainActor func deliver(_ text: String) async throws -> String {
            if quick { return try await model.messageQuickChat(text, conversationID: manager.id, entryID: id) }
            return try await model.messageGoalManager(text, entryID: id, conversationID: manager.id)
        }
        let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let attachments = p.attachments, !attachments.isEmpty else {
            return HostAPI.CommandResult(outcome: try await deliver(text), duplicate: false, entryID: id)
        }
        try Self.checkAttachments(attachments, allowingFiles: quick)
        guard let directory = model.discussionAttachmentDirectory(quick ? .quickChat : .goalManager) else { throw HostAPI.Failure(.rejected, "This host can't store attachments") }
        var links: [String] = []
        do {
            // One folder for the message's images, as the Mac gives each paste.
            let namespace = UUID().uuidString
            for attachment in attachments {
                if let filename = attachment.filename {
                    links.append(try LedgerAttachments.storeFile(attachment.data, named: filename, directory: directory, namespace: namespace))
                } else {
                    links.append(try LedgerAttachments.storePNG(attachment.data, directory: directory, namespace: namespace))
                }
            }
            let outcome = try await deliver(([text] + links).filter { !$0.isEmpty }.joined(separator: "\n\n"))
            return HostAPI.CommandResult(outcome: outcome, duplicate: false, entryID: id)
        } catch {
            // Kept when the message may have reached the manager: its entry links them.
            if (quick ? model.view.discussionForQuickChat(manager.id) : model.view.discussionForManager(manager.id))?.entries.contains(where: { $0.id == id }) != true { Self.removeStored(links, directory: directory) }
            throw error
        }
    }

    /// A file the goal manager's discussion links (feature `manager.attachments`), with
    /// `goal.attachment`'s checks: linked by one of the current discussion's entries, inside
    /// its folder's `assets`, no symbolic links. Every refusal looks the same; reading changes nothing.
    func managerAttachment(_ q: HostAPI.ManagerAttachmentQuery, quick: Bool = false) throws -> HostAPI.AttachmentChunk {
        let session = quick ? q.conversationID.flatMap(model.view.quickChat) : model.view.goalManager(q.conversationID)
        let discussion = session.flatMap { quick ? model.view.discussionForQuickChat($0.id) : model.view.discussionForManager($0.id) }
        return try discussionAttachment(q, entries: discussion?.entries ?? [], quick: quick)
    }

    func discussionAttachment(_ q: HostAPI.ManagerAttachmentQuery, entries: [GoalLedgerEntry], quick: Bool) throws -> HostAPI.AttachmentChunk {
        let missing = HostAPI.Failure(.notFound, "This discussion has no attachment \(q.path)")
        guard entries.contains(where: { $0.deletedAt == nil && $0.body.contains(q.path) && LedgerMarkdown.readableTargets($0, surface: quick ? .quickChat : .manager).contains(q.path) }) == true,
              let url = LedgerMarkdown.attachmentURL(q.path), let directory = model.discussionAttachmentDirectory(quick ? .quickChat : .goalManager),
              let file = LedgerMarkdown.attachmentFile(url, directory: directory) else { throw missing }
        return try chunk(of: file, goalID: "", path: q.path, offset: q.offset, length: q.length)
    }

    /// The Mac page's Clear. A repeated request ID does nothing.
    func clearManager(_ p: HostAPI.ManagerClear, quick: Bool = false) async throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if quick {
            guard let target = p.conversationID, model.view.quickChat(target) != nil else { throw HostAPI.Failure(.notFound, "That quick chat is closed.") }
            let cleared = try await model.clearQuickChat(conversationID: target, requestID: id)
            return HostAPI.CommandResult(outcome: "cleared", duplicate: !cleared)
        }
        guard let manager = model.view.goalManager(p.conversationID) else { throw HostAPI.Failure(.notFound, "There's no goal manager. Set one up in ymux on the Mac.") }
        let cleared = try await model.clearGoalManager(requestID: id, conversationID: manager.id)
        return HostAPI.CommandResult(outcome: "cleared", duplicate: !cleared)
    }

    func currentManagerMarks() -> [String: (clears: Int, lastID: String?)] {
        Dictionary(uniqueKeysWithValues: model.view.goalManagers.map { manager in
            let discussion = model.view.discussionForManager(manager.id)
            return (manager.id, (discussion?.clears ?? 0, discussion?.entries.last?.id))
        })
    }

    /// Default events keep their original names. Old subscribers skip unfamiliar events
    /// in revision order without ever displaying a second conversation's messages.
    func managerEvents() {
        let chats = quickChatStates()
        if chats != sentQuickChats {
            sentQuickChats = chats
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.quickChatListChanged.rawValue, params: HostAPI.ManagerList(revision: revision, conversations: chats)))
        }
        let states = managerStates()
        let previous = sentManagers
        sentManagers = states
        if states != previous, max(states.count, previous.count) > 1 {
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.managerListChanged.rawValue, params: HostAPI.ManagerList(revision: revision, conversations: states)))
        }
        if states.first != previous.first {
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.managerChanged.rawValue, params: HostAPI.ManagerChanged(revision: revision, manager: states.first)))
        }
        let marks = managerMarks
        managerMarks = currentManagerMarks()
        for (index, state) in states.enumerated() {
            let id = state.sessionID, clears = state.clears
            let entries = model.view.discussionForManager(id)?.entries ?? []
            var from: Int?
            if let mark = marks[id], mark.clears == clears, index > 0 || id == previous.first?.sessionID {
                if let last = mark.lastID { from = entries.lastIndex { $0.id == last }.map { $0 + 1 } }
                else { from = 0 }
            }
            if from == nil {
                revision += 1
                let event: HostAPI.Event = index == 0 ? .managerDiscussionCleared : .managerConversationCleared
                send(HostEventMessage(event: event.rawValue, params: HostAPI.ManagerDiscussionCleared(revision: revision, sessionID: id, clears: clears)))
            }
            let added = entries[(from ?? 0)...].suffix(Self.discussionPageLimit)
            guard !added.isEmpty else { continue }
            revision += 1
            let event: HostAPI.Event = index == 0 ? .managerDiscussionAppended : .managerConversationAppended
            send(HostEventMessage(event: event.rawValue, params: HostAPI.ManagerDiscussionAppended(revision: revision, sessionID: id, clears: clears, entries: added.map(Self.wireEntry))))
        }
    }
}
