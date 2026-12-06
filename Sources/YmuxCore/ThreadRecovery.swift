import Foundation

/// A thread may be loaded only in the old host, persisted on disk, or still blank.
/// An unloaded handle alone never authorizes replacing a conversation.
@MainActor enum ThreadRecovery {
    static func restore(session: Session, hasReceipt: Bool,
                        read: () async throws -> Object,
                        resume: () async throws -> Object,
                        start: () async throws -> Object) async throws -> Object {
        // Legacy snapshots can have control-only revisions without any work being sent.
        let blankHandoff = session.handoffContext != nil && session.threadStartedAt != nil && session.reportedTurnID == nil
        let untouched = !hasReceipt && session.activeTurn == nil && (blankHandoff ||
            (session.intent.isEmpty && session.latestOutput.isEmpty && session.lastOutcome.isEmpty))
        guard untouched else { return try await resume() }
        do {
            let result = try await read()
            if string(object(object(result["thread"])["status"])["type"]) != "notLoaded" { return result }
        } catch {
            let message = error.localizedDescription
            guard message.contains("thread not loaded") || message.contains("no rollout found")
                    || message.contains("thread not found") else { throw error }
        }
        do { return try await resume() }
        catch {
            // Only this explicit provider response establishes that no saved
            // rollout exists. Timeouts and other ambiguous failures propagate.
            guard error.localizedDescription.contains("no rollout found") else { throw error }
            return try await start()
        }
    }
}
