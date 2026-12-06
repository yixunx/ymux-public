import Foundation

/// A full `thread/resume` response holds every item of the thread, and compaction
/// doesn't shrink it. A long-lived lead's response can pass the 64 MiB message limit,
/// which drops the whole Codex connection and with it every other session (#237).
/// ymux's own resumes leave the turns out and fetch only what they use.
@MainActor extension Coordinator {
    /// Enough to find the latest turn that isn't only a compaction.
    nonisolated static let recentTurnCount = 3
    /// Turns per request when a whole conversation is needed.
    nonisolated static let historyPageSize = 5

    /// Resumes with the thread's latest turns in `thread.turns`, oldest first.
    func resumeWithRecentTurns(_ session: Session) async throws -> Object {
        var result = try await resumeWithoutTurns(session)
        var thread = object(result["thread"])
        // A host that ignored excludeTurns has already sent them.
        guard (thread["turns"] as? [Object] ?? []).isEmpty else { return result }
        do {
            let page = try await client.call("thread/turns/list", ["threadId": session.threadID, "limit": Self.recentTurnCount, "sortDirection": "desc", "itemsView": "full"], timeout: 120)
            thread["turns"] = Array((page["data"] as? [Object] ?? []).reversed())
        } catch {
            guard providerRefused(error) else { throw error }
            return try await fullResume(session)
        }
        result["thread"] = thread
        return result
    }

    /// Resumes with every turn in `thread.turns`, fetched a few at a time, for a
    /// conversation handed to another provider.
    func resumeWithAllTurns(_ session: Session) async throws -> Object {
        var result = try await resumeWithoutTurns(session)
        var thread = object(result["thread"])
        guard (thread["turns"] as? [Object] ?? []).isEmpty else { return result }
        var turns: [Object] = [], cursor: String?
        do {
            repeat {
                var params: Object = ["threadId": session.threadID, "limit": Self.historyPageSize, "sortDirection": "asc", "itemsView": "full"]
                if let cursor { params["cursor"] = cursor }
                let page = try await client.call("thread/turns/list", params, timeout: 120)
                turns += page["data"] as? [Object] ?? []
                cursor = page["nextCursor"] as? String
            } while cursor != nil
        } catch {
            guard providerRefused(error) else { throw error }
            return try await fullResume(session)
        }
        thread["turns"] = turns
        result["thread"] = thread
        return result
    }

    private func resumeWithoutTurns(_ session: Session) async throws -> Object {
        trustManagedFolder(session)
        var params = Self.resumeParameters(session, routing: routingInstructions(for: session), conditions: instructionConditions(for: session))
        params["excludeTurns"] = true
        return try await client.call("thread/resume", params, timeout: 120)
    }
    private func fullResume(_ session: Session) async throws -> Object {
        trustManagedFolder(session)
        return try await client.call("thread/resume", Self.resumeParameters(session, routing: routingInstructions(for: session), conditions: instructionConditions(for: session)), timeout: 120)
    }
    /// The host answered and said no (an older Codex, or a thread with no saved turns
    /// yet). A lost connection or a timeout says nothing about the method.
    private func providerRefused(_ error: Error) -> Bool {
        client.connected && !error.localizedDescription.contains("timed out")
    }
}
