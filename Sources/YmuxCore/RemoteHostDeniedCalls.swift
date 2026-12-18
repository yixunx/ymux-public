import Foundation
import YmuxProtocol

/// Allowing a denied call of this host's agents from the Mac's window (#477; docs/architecture.md,
/// "Allowing a denied call"). The host sends the user's permission and keeps its state; this Mac asks
/// once, while connected, and never again by itself. Until the host's data shows what became of the
/// click, the request shows it from here, and never as sent.
struct PendingAllow: Equatable, Sendable {
    enum Stage: Sendable {
        /// Waiting for the host's answer, or for its data to show what it answered.
        case asking, taken
        /// The connection ended first.
        case lost
        /// No answer, on a connection that still works.
        case unanswered
    }
    var goalID: String
    /// The link's `attempts` that the user saw. Once the host's are higher, it has the click.
    var attempt: Int
    var stage = Stage.asking
    var isUnderWay: Bool { stage == .asking || stage == .taken }

    /// What the request shows meanwhile, over what the host last sent.
    func apply(to link: inout HostAPI.DeniedCallLink, connected: Bool, host: String) {
        guard (link.attempts ?? 0) == attempt else { return }
        let (delivery, problem): (DeniedCallLink.Delivery, String?) = switch stage {
        case .asking, .taken: (.sending, nil)
        case .lost: connected ? (.failed, "The connection to \(host) closed before it got this.")
            : (.unconfirmed, "The connection to \(host) closed before it answered, so this may have been sent.")
        case .unanswered: (.unconfirmed, "\(host) hasn’t answered, so this may still be sent.")
        }
        link.delivery = delivery.rawValue; link.problem = problem
    }
}

extension RemoteHost {
    public var deniedCallBlocker: String? {
        link == .connected ? nil : "\(config.name) is offline. You can allow this once it’s connected again."
    }

    public func allowDeniedCall(_ goalID: String, call id: String, similar: Bool, shown: String) async throws {
        guard link == .connected else { throw YmuxError.message("\(config.name) is offline, so nothing was sent.") }
        guard let shownLink = hostLink(goalID, id) else { throw Coordinator.requestChanged }
        // A second click, or a click in another window.
        let attempt = shownLink.attempts ?? 0
        if Self.underWay(shownLink) { return }
        if let earlier = allowing[id], earlier.isUnderWay, earlier.attempt == attempt { return }
        allowing[id] = PendingAllow(goalID: goalID, attempt: attempt)
        do {
            _ = try await client.allowDeniedCall(HostAPI.DeniedCallPermission(goalID: goalID, callID: id, attempt: attempt, similar: similar, text: shown))
            // The data that shows it may already be here.
            if allowing[id]?.stage == .asking { allowing[id]?.stage = .taken }
        } catch let failure as HostAPI.Failure {
            allowing[id] = nil
            throw YmuxError.message("\(config.name): \(failure.message)")
        } catch HostClient.ClientError.timedOut { allowing[id]?.stage = .unanswered }
        catch { allowing[id]?.stage = .lost }
    }

    /// A new connection, whose data is complete: a click it doesn't show never reached the host.
    func loseAllowedCalls() {
        for id in allowing.keys where allowing[id]?.stage != .asking { allowing[id]?.stage = .lost }
    }

    /// Forgets the clicks whose end the host's data shows.
    func settleAllowedCalls() {
        for (id, pending) in allowing {
            let call = workspaceData?.sessions.lazy.compactMap { $0.deniedCalls?.first { $0.id == id } }.first
            if let link = hostLink(pending.goalID, id), call != nil {
                if (link.attempts ?? 0) != pending.attempt, !Self.underWay(link) { allowing[id] = nil }
                continue
            }
            allowing[id] = nil
            // The request went away while the message waited for the agent's turn to end.
            if pending.stage != .asking, let call, call.allowedAt == nil { onCommandFailed?("\(config.name): \(Coordinator.requestChanged.localizedDescription)") }
        }
    }
    private static func underWay(_ link: HostAPI.DeniedCallLink) -> Bool { link.delivery == DeniedCallLink.Delivery.waiting.rawValue || link.delivery == DeniedCallLink.Delivery.sending.rawValue }
    /// The link as the host last sent it.
    private func hostLink(_ goalID: String, _ id: String) -> HostAPI.DeniedCallLink? {
        workspaceData?.goals.first { $0.id == goalID }?.deniedCallLinks?.values.first { $0.id == id }
    }
}
