import Foundation
import YmuxProtocol

/// The goal manager's discussion over the host API (feature `managerDiscussion`, #280).
extension HostService {
    func managerState() -> HostAPI.ManagerState? {
        guard let manager = model.topManager else { return nil }
        let phase = model.view.phase(of: manager)
        return HostAPI.ManagerState(sessionID: manager.id, title: model.view.agentName(manager), provider: manager.provider.rawValue, model: manager.modelChoice?.model,
                                    phase: Self.name(phase), phaseTitle: phase.title, running: manager.activeTurn != nil,
                                    clearBlocker: model.goalManagerClearBlocker(), clears: model.view.managerDiscussionClears, total: model.managerDiscussion.count, inboxCount: model.view.managerInboxCount)
    }

    /// Newest first; `before` pages back, as `goal.discussion` does.
    func managerDiscussion(_ query: HostAPI.ManagerDiscussionQuery) throws -> HostAPI.ManagerDiscussion {
        let entries = model.managerDiscussion
        let size = max(1, min(Self.discussionPageLimit, query.limit ?? 20))
        let end: Int
        if let before = query.before {
            guard let index = entries.firstIndex(where: { $0.id == before }) else { throw HostAPI.Failure(.badCursor, "Unknown cursor; read the newest page again") }
            end = index
        } else { end = entries.count }
        let start = max(0, end - size)
        return HostAPI.ManagerDiscussion(revision: revision, sessionID: model.topManager?.id ?? "", clears: model.view.managerDiscussionClears,
                                         entries: entries[start..<end].reversed().map(Self.wireEntry), before: start > 0 ? entries[start].id : nil, total: entries.count)
    }

    /// The Mac page's path (`messageGoalManager`); the request ID becomes the entry's ID,
    /// so a resent request finds its message and does nothing. Its images (feature
    /// `manager.attachments`, #325) are stored in the goal manager's attachment folder, as a
    /// paste on its page is, and linked under the text; the manager gets their paths. If the
    /// message is refused, they're removed again. A repeat finds its entry before storing anything.
    func messageManager(_ p: HostAPI.ManagerMessage) async throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if let earlier = model.managerDiscussion.first(where: { $0.id == id }) {
            guard earlier.authorID == "human" else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
            return HostAPI.CommandResult(outcome: "sent", duplicate: true, entryID: id)
        }
        guard model.topManager != nil else { throw HostAPI.Failure(.notFound, "There's no goal manager. Set one up in ymux on the Mac.") }
        let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let attachments = p.attachments, !attachments.isEmpty else {
            return HostAPI.CommandResult(outcome: try await model.messageGoalManager(text, entryID: id), duplicate: false, entryID: id)
        }
        try Self.checkAttachments(attachments)
        guard let directory = model.discussionAttachmentDirectory(.goalManager) else { throw HostAPI.Failure(.rejected, "This host can't store attachments") }
        var links: [String] = []
        do {
            // One folder for the message's images, as the Mac gives each paste.
            let namespace = UUID().uuidString
            for attachment in attachments { links.append(try LedgerAttachments.storePNG(attachment.data, directory: directory, namespace: namespace)) }
            let outcome = try await model.messageGoalManager(([text] + links).filter { !$0.isEmpty }.joined(separator: "\n\n"), entryID: id)
            return HostAPI.CommandResult(outcome: outcome, duplicate: false, entryID: id)
        } catch {
            // Kept when the message may have reached the manager: its entry links them.
            if !model.managerDiscussion.contains(where: { $0.id == id }) { Self.removeStored(links, directory: directory) }
            throw error
        }
    }

    /// A file the goal manager's discussion links (feature `manager.attachments`), with
    /// `goal.attachment`'s checks: linked by one of the current discussion's entries, inside
    /// its folder's `assets`, no symbolic links. Every refusal looks the same; reading changes nothing.
    func managerAttachment(_ q: HostAPI.ManagerAttachmentQuery) throws -> HostAPI.AttachmentChunk {
        let missing = HostAPI.Failure(.notFound, "The goal manager's discussion has no attachment \(q.path)")
        guard model.managerDiscussion.contains(where: { $0.deletedAt == nil && $0.body.contains(q.path) && LedgerMarkdown.readableTargets($0, surface: .manager).contains(q.path) }),
              let url = LedgerMarkdown.attachmentURL(q.path), let directory = model.discussionAttachmentDirectory(.goalManager),
              let file = LedgerMarkdown.attachmentFile(url, directory: directory) else { throw missing }
        return try chunk(of: file, goalID: "", path: q.path, offset: q.offset, length: q.length)
    }

    /// The Mac page's Clear. A repeated request ID does nothing.
    func clearManager(_ p: HostAPI.ManagerClear) async throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        guard model.topManager != nil else { throw HostAPI.Failure(.notFound, "There's no goal manager. Set one up in ymux on the Mac.") }
        let cleared = try await model.clearGoalManager(requestID: id)
        return HostAPI.CommandResult(outcome: "cleared", duplicate: !cleared)
    }

    func currentManagerMark() -> (sessionID: String, clears: Int, lastID: String?)? {
        guard let manager = model.topManager else { return nil }
        return (manager.id, model.view.managerDiscussionClears, model.managerDiscussion.last?.id)
    }

    /// Part of a batch: the goal manager's state when it changed, then its discussion's
    /// new entries, after a `cleared` event when it started over.
    func managerEvents() {
        let state = managerState()
        if state != sentManager {
            sentManager = state; revision += 1
            send(HostEventMessage(event: HostAPI.Event.managerChanged.rawValue, params: HostAPI.ManagerChanged(revision: revision, manager: state)))
        }
        guard let manager = model.topManager else { managerMark = nil; return }
        let entries = model.managerDiscussion, clears = model.view.managerDiscussionClears
        // Where the client's copy ends; nil when it must start over (a clear, another manager).
        var from: Int?
        if let mark = managerMark, mark.sessionID == manager.id, mark.clears == clears {
            if let last = mark.lastID { from = entries.lastIndex { $0.id == last }.map { $0 + 1 } } else { from = 0 }
        }
        if let from { send(entries[from...].suffix(Self.discussionPageLimit), manager: manager.id, clears: clears, reset: false) }
        else { send(entries.suffix(Self.discussionPageLimit), manager: manager.id, clears: clears, reset: true) }
    }
    private func send(_ entries: ArraySlice<GoalLedgerEntry>, manager: String, clears: Int, reset: Bool) {
        managerMark = (manager, clears, model.managerDiscussion.last?.id)
        if reset {
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.managerDiscussionCleared.rawValue, params: HostAPI.ManagerDiscussionCleared(revision: revision, sessionID: manager, clears: clears)))
        }
        guard !entries.isEmpty else { return }
        revision += 1
        send(HostEventMessage(event: HostAPI.Event.managerDiscussionAppended.rawValue, params: HostAPI.ManagerDiscussionAppended(revision: revision, sessionID: manager, clears: clears, entries: entries.map(Self.wireEntry))))
    }
}
