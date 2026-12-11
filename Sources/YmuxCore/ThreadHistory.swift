import Foundation

/// A full `thread/resume` response holds every item of the thread, and compaction
/// doesn't shrink it. A long-lived lead's response can pass the 64 MiB message limit,
/// which drops the whole Codex connection and with it every other session (#237).
/// ymux's own resumes leave the turns out and fetch only what they use.
///
/// One turn can pass the limit by itself, too: a worker that ran a test for 19 hours in
/// one turn had 69 MiB of saved command output in it, so listing its latest turns with
/// their full items dropped the connection on every reconnect (#445). Restoring now lists
/// the turns' summaries (the first user message and the final answer) and reads a turn's
/// items only where it needs them, a page at a time without saved command output. A
/// provider change, which needs everything, reads each turn's items a page at a time.
@MainActor extension Coordinator {
    /// Enough to find the latest turn that isn't only a compaction.
    nonisolated static let recentTurnCount = 3
    /// Turns per request when a whole conversation is needed and the host can't page items.
    nonisolated static let historyPageSize = 5
    /// Turns per request when only their IDs and states are listed.
    nonisolated static let turnListPageSize = 50
    /// Items per request: each saved command output is at most 64 KiB, so a page stays a few MiB.
    nonisolated static let itemPageSize = 50
    /// A compaction turn (`/compact`) has a handful of items; a turn with more is real work.
    nonisolated static let compactionCheckSize = 20

    /// Resumes with the thread's latest turns in `thread.turns`, oldest first. Each turn's
    /// items are its summary: the first user message and the final agent message. A
    /// completed turn with no agent message may be a compaction, which only its other items
    /// show, so those few are read.
    func resumeWithRecentTurns(_ session: Session) async throws -> Object {
        var result = try await resumeWithoutTurns(session)
        var thread = object(result["thread"])
        // A host that ignored excludeTurns has already sent them.
        guard (thread["turns"] as? [Object] ?? []).isEmpty else { return result }
        do { thread["turns"] = try await recentTurns(session) }
        catch {
            guard providerRefused(error) else { throw error }
            return try await fullResume(session)
        }
        result["thread"] = thread
        return result
    }
    /// The thread's latest turns, oldest first, as `resumeWithRecentTurns` has them. Codex also
    /// lists them during a restart drain, without a resume (#462).
    func recentTurns(_ session: Session) async throws -> [Object] {
        let page = try await client.call("thread/turns/list", ["threadId": session.threadID, "limit": Self.recentTurnCount, "sortDirection": "desc", "itemsView": "summary"], timeout: 120)
        var turns = Array((page["data"] as? [Object] ?? []).reversed())
        for i in turns.indices where Self.mayBeCompaction(turns[i]) {
            if let items = try await wholeTurnItems(session, turnID: string(turns[i]["id"])) { turns[i]["items"] = items }
        }
        return turns
    }

    /// A summary that leaves out what `isCompactionOnly` decides on.
    nonisolated static func mayBeCompaction(_ turn: Object) -> Bool {
        string(turn["itemsView"]) != "full" && string(turn["status"]) == "completed"
            && !(turn["items"] as? [Object] ?? []).contains { string($0["type"]) == "agentMessage" }
    }

    /// A short turn's items, without saved command and tool output, or nil when the turn
    /// has more than a compaction would or the host can't list items.
    private func wholeTurnItems(_ session: Session, turnID: String) async throws -> [Object]? {
        guard !turnID.isEmpty else { return nil }
        let page: Object
        do {
            page = try await client.call("thread/items/list", ["threadId": session.threadID, "turnId": turnID, "limit": Self.compactionCheckSize, "sortDirection": "desc",
                                                                "deferOutput": ["commandExecution": true, "mcpToolCall": true]], timeout: 120)
        } catch {
            guard providerRefused(error) else { throw error }
            return nil
        }
        guard let entries = page["data"] as? [Object], page["nextCursor"] == nil || page["nextCursor"] is NSNull else { return nil }
        return entries.reversed().map { object($0["item"]) }
    }

    /// Resumes with every turn in `thread.turns` and all their items, for a conversation
    /// handed to another provider. Turns are listed without items, then each turn's items
    /// are read a page at a time, so no message holds more than a page of them.
    func resumeWithAllTurns(_ session: Session) async throws -> Object {
        var result = try await resumeWithoutTurns(session)
        var thread = object(result["thread"])
        guard (thread["turns"] as? [Object] ?? []).isEmpty else { return result }
        var turns: [Object]
        do {
            turns = try await listTurns(session, itemsView: "notLoaded", pageSize: Self.turnListPageSize)
        } catch {
            guard providerRefused(error) else { throw error }
            return try await fullResume(session)
        }
        do {
            for i in turns.indices { turns[i]["items"] = try await turnItems(session, turnID: string(turns[i]["id"])); turns[i]["itemsView"] = "full" }
        } catch {
            // An older host lists turns but not items: whole turns, a few at a time.
            guard providerRefused(error) else { throw error }
            turns = try await listTurns(session, itemsView: "full", pageSize: Self.historyPageSize)
        }
        thread["turns"] = turns
        result["thread"] = thread
        return result
    }

    private func listTurns(_ session: Session, itemsView: String, pageSize: Int) async throws -> [Object] {
        var turns: [Object] = [], cursor: String?
        repeat {
            var params: Object = ["threadId": session.threadID, "limit": pageSize, "sortDirection": "asc", "itemsView": itemsView]
            if let cursor { params["cursor"] = cursor }
            let page = try await client.call("thread/turns/list", params, timeout: 120)
            turns += page["data"] as? [Object] ?? []
            cursor = page["nextCursor"] as? String
        } while cursor != nil
        return turns
    }

    private func turnItems(_ session: Session, turnID: String) async throws -> [Object] {
        var items: [Object] = [], cursor: String?
        repeat {
            var params: Object = ["threadId": session.threadID, "turnId": turnID, "limit": Self.itemPageSize, "sortDirection": "asc"]
            if let cursor { params["cursor"] = cursor }
            let page = try await client.call("thread/items/list", params, timeout: 120)
            guard let entries = page["data"] as? [Object] else { throw YmuxError.message("Codex did not list the items of turn \(turnID)") }
            items += entries.map { object($0["item"]) }
            cursor = page["nextCursor"] as? String
        } while cursor != nil
        return items
    }

    private func resumeWithoutTurns(_ session: Session) async throws -> Object {
        trustManagedFolder(session)
        var params = Self.resumeParameters(session, routing: routingInstructions(for: session))
        params["excludeTurns"] = true
        return try await client.call("thread/resume", params, timeout: 120)
    }
    private func fullResume(_ session: Session) async throws -> Object {
        trustManagedFolder(session)
        return try await client.call("thread/resume", Self.resumeParameters(session, routing: routingInstructions(for: session)), timeout: 120)
    }
    /// The host answered and said no (an older Codex, or a thread with no saved turns
    /// yet). A lost connection or a timeout says nothing about the method.
    private func providerRefused(_ error: Error) -> Bool {
        client.connected && !error.localizedDescription.contains("timed out")
    }
}
