import Foundation

/// A Codex session whose restore keeps failing (#445). A worker's 19-hour turn held more
/// than the WebSocket limit, so each reconnect resumed it, lost the connection for every
/// session, and reconnected, every 3 to 4 seconds. ymux now counts each session's failed
/// restores: a session that was being restored when the connection dropped goes after
/// the others next time, alone, and one that takes the connection down again alone (or
/// that Codex refuses three times) is no longer restored automatically. Its name is in
/// the connection status; Refresh status tries again, and it can be archived as it is.
public struct RestoreFailure: Equatable, Sendable {
    /// Failed restores in a row.
    public var count: Int
    /// The last failure's error.
    public var reason: String
    /// Whether the last failure was the connection dropping.
    public var connectionLost: Bool
    /// ymux stopped restoring it.
    public var stopped: Bool
    /// Drops of the connection while a session was being restored alone, before ymux stops.
    public static let connectionLossLimit = 2
    /// Failed restores with the connection intact (Codex refused, a timeout), before ymux stops.
    public static let refusalLimit = 3
}

@MainActor extension Coordinator {
    /// Counts a failed restore of a Codex session that started while connected.
    func noteRestoreFailure(_ id: String, _ error: Error) {
        if case CodexRPCError.serverDraining = error { return }
        if hostDraining { return }
        let lost = !client.connected
        // A deliberate disconnect (Reconnect, quit) isn't this session's fault.
        if lost, !restoresAtDisconnect.contains(id) { return }
        var failure = restoreFailures[id] ?? RestoreFailure(count: 0, reason: "", connectionLost: false, stopped: false)
        failure.count += 1; failure.reason = error.localizedDescription; failure.connectionLost = lost
        if lost {
            // Only a drop while nothing else was being restored is clearly this session's.
            let alone = restoresAtDisconnect == [id]
            failure.stopped = failure.stopped || (alone && failure.count >= RestoreFailure.connectionLossLimit)
        } else {
            failure.stopped = failure.stopped || failure.count >= RestoreFailure.refusalLimit
        }
        restoreFailures[id] = failure
    }
    /// Whether ymux stopped restoring this session.
    public func restoreStopped(_ id: String) -> Bool { restoreFailures[id]?.stopped == true }
    func sessionName(_ id: String) -> String {
        let title = state.sessions.first { $0.id == id }?.title ?? ""
        return "“\(title.isEmpty ? String(id.prefix(8)) : title)”"
    }
    /// Names the sessions ymux stopped restoring, for the connection status.
    func stoppedRestoresDescription() -> String? {
        let stopped = state.sessions.filter { !$0.archived && restoreFailures[$0.id]?.stopped == true }
        guard !stopped.isEmpty else { return nil }
        let names = stopped.map { s in "\(sessionName(s.id)) (\(restoreFailures[s.id]?.reason ?? ""))" }.joined(separator: ", ")
        return "ymux stopped restoring \(names) after repeated failures; the other sessions are available. Refresh its status to try again, or archive it."
    }
    /// Why the last connect didn't stay connected, naming the sessions it was restoring.
    func lostWhileRestoringDescription() -> String {
        let names = state.sessions.filter { restoresAtDisconnect.contains($0.id) }.map { sessionName($0.id) }
        let reason = lastDisconnectReason.isEmpty ? "" : ": " + lastDisconnectReason
        return names.isEmpty ? "Connection lost after connecting" + reason
            : "Connection lost while restoring " + names.joined(separator: ", ") + reason
    }
    /// What `ymux_inspect_session` says about a session's failed restores.
    func restoreInfo(_ id: String) -> Any {
        guard let failure = restoreFailures[id] else { return NSNull() }
        return ["failures": failure.count, "lastError": failure.reason, "stopped": failure.stopped,
                "note": failure.stopped ? "ymux stopped restoring this session; its last state is unknown. Archive it, or refresh it to try again." : "The last restore failed; ymux will try again."] as Object
    }
}
