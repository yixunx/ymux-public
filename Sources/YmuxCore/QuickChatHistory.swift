import Foundation
import YmuxProtocol

extension HostService {
    func quickChatHistory(_ request: HostAPI.ChatHistoryRequest) async throws -> HostAPI.ChatHistory {
        var result = HostAPI.ChatHistory()
        switch request.operation {
        case .list:
            result.items = try await model.pastSessions(.quickChat).map { item in
                .init(id: item.id, sessionID: item.sessionID, provider: item.provider.rawValue, title: item.title,
                      projectID: item.projectID, projectName: item.projectName, startedAt: item.startedAt, lastUsedAt: item.lastUsedAt,
                      messages: item.messages, bytes: item.bytes, model: HostWorkspaceMapping.ref(item.model), fromTranscript: item.fromTranscript)
            }
        case .search:
            result.matches = try await model.searchPastSessions(.quickChat, query: request.query ?? "").map {
                .init(id: $0.id, entryID: $0.entryID, before: $0.excerpt?.before, text: $0.excerpt?.match, after: $0.excerpt?.after)
            }
        case .read, .attachment, .restore, .problem:
            guard let id = request.ids.first, let item = try await model.pastSessions(.quickChat).first(where: { $0.id == id }) else {
                throw HostAPI.Failure(.notFound, "That quick chat is no longer in Past Sessions.")
            }
            if request.operation == .restore { try await model.restorePastSession(id) }
            else if request.operation == .problem { result.problem = await model.restoreProblem(item) }
            else if request.operation == .attachment {
                guard let query = request.attachment else { throw HostAPI.Failure(.badRequest, "Choose an attachment.") }
                result.attachment = try discussionAttachment(query, entries: try await model.pastSessionEntries(id), quick: true)
            }
            else { result.entries = try await model.pastSessionEntries(id).map(Self.wireEntry) }
        case .delete:
            let available = Set(try await model.pastSessions(.quickChat).map(\.id))
            guard Set(request.ids).isSubset(of: available) else { throw HostAPI.Failure(.notFound, "That quick chat is no longer in Past Sessions.") }
            try await model.deletePastSessions(request.ids, kind: .quickChat)
        case .importEarlier: await model.importEarlierSessions(.quickChat)
        }
        return result
    }
}

extension RemoteHost {
    private func history(_ request: HostAPI.ChatHistoryRequest, kind: SessionDiscussionKind = .quickChat) async throws -> HostAPI.ChatHistory {
        guard kind == .quickChat, hello?.supports(.quickChat) == true else { throw YmuxError.message("This host doesn't support Past Sessions.") }
        return try await client.quickChatHistory(request)
    }

    public func pastSessions(_ kind: SessionDiscussionKind) async throws -> [PastSession] {
        try await (history(.init(.list), kind: kind).items ?? []).compactMap { item in
            guard let provider = AgentProvider(rawValue: item.provider) else { return nil }
            return PastSession(id: item.id, kind: kind, sessionID: item.sessionID, threadID: "", provider: provider,
                               model: HostWorkspaceMapping.choice(item.model), title: item.title, projectID: item.projectID, projectName: item.projectName,
                               startedAt: item.startedAt, lastUsedAt: item.lastUsedAt, messages: item.messages, bytes: item.bytes, fromTranscript: item.fromTranscript)
        }
    }

    public func searchPastSessions(_ kind: SessionDiscussionKind, query: String) async throws -> [PastSessionMatch] {
        try await (history(.init(.search, query: query), kind: kind).matches ?? []).map { match in
            let excerpt = match.text.map { DiscussionSearch.Excerpt(before: match.before ?? "", match: $0, after: match.after ?? "") }
            return PastSessionMatch(id: match.id, entryID: match.entryID, excerpt: excerpt)
        }
    }

    public func pastSessionEntries(_ id: String) async throws -> [GoalLedgerEntry] {
        let entries = try await (history(.init(.read, ids: [id])).entries ?? []).map(HostWorkspaceMapping.ledgerEntry)
        _ = await mirrorQuickChatFiles(id, entries: entries, past: true)
        return entries
    }

    public func importEarlierSessions(_ kind: SessionDiscussionKind) async {
        _ = try? await history(.init(.importEarlier), kind: kind)
    }

    public func restoreBlocker(_ kind: SessionDiscussionKind) -> String? {
        if kind != .quickChat { return "This host doesn't support manager history." }
        return link == .connected ? nil : "\(config.name) is offline."
    }

    public func restoreProblem(_ past: PastSession) async -> String? {
        do { return try await history(.init(.problem, ids: [past.id]), kind: past.kind).problem }
        catch { return error.localizedDescription }
    }

    public func restorePastSession(_ id: String) async throws {
        _ = try await history(.init(.restore, ids: [id]))
        try await waitForChat { $0.quickChats.contains { chat in self.view.discussionForQuickChat(chat.id)?.conversationID == id } }
    }

    public func deletePastSessions(_ ids: [String], kind: SessionDiscussionKind) async throws {
        _ = try await history(.init(.delete, ids: ids), kind: kind)
    }

    /// A mutation response can precede the workspace batch that publishes its target.
    /// Wait for that ID before selecting it, so selection never defaults to a sibling.
    func waitForChat(_ ready: (WorkspaceView) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !ready(view) {
            guard link == .connected, Date() < deadline else { throw YmuxError.message("Refresh the connection to see this quick chat.") }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    public func earlierQuickChatEntries(_ id: String, before: String, clears: Int) async throws -> [GoalLedgerEntry] {
        var cursor: String? = before
        var entries: [GoalLedgerEntry] = []
        while let pageID = cursor, entries.count < ManagerDiscussion.limit {
            try Task.checkCancellation()
            let page = try await client.quickChatDiscussion(id, before: pageID)
            guard page.sessionID == id, page.clears == clears, page.before != pageID else { return [] }
            entries += page.entries.map(HostWorkspaceMapping.ledgerEntry)
            cursor = page.before
        }
        return entries.reversed()
    }

    /// The discussion WebView reads a host-specific mirror. Only copy files referenced by
    /// the requested conversation. The server checks that membership again on every chunk.
    public func mirrorQuickChatFiles(_ id: String, entries: [GoalLedgerEntry], past: Bool = false) async -> Bool {
        guard let directory = discussionAttachmentDirectory(.quickChat), link == .connected else { return false }
        var changed = false
        for path in Set(entries.flatMap { LedgerMarkdown.readableTargets($0, surface: .quickChat) }) {
            guard !Task.isCancelled, let file = Self.mirrorFile(path, in: directory),
                  !FileManager.default.fileExists(atPath: file.path) else { continue }
            do {
                var data = Data()
                if past {
                    var request = HostAPI.ChatHistoryRequest(.attachment, ids: [id])
                    repeat {
                        request.attachment = .init(path: path, offset: data.count)
                        guard let chunk = try await history(request).attachment, !chunk.data.isEmpty else { throw YmuxError.message("Missing attachment") }
                        data += chunk.data
                        if data.count >= chunk.size { break }
                    } while true
                } else {
                    data = try await client.managerAttachment(path: path, conversationID: id, quick: true)
                }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                changed = true
            } catch { continue }
        }
        return changed
    }
}
