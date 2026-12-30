import Foundation
@testable import YmuxCore

/// A `TerminalBackend` for tests, standing in for the Mac's terminal pool. Each hook
/// does what the test gives it; without one, `launch` fails as a missing terminal
/// did and `stop` does nothing, as the coordinator's old closures did when unset.
@MainActor final class FakeTerminals: TerminalBackend {
    var onLaunch: ((Session) async throws -> Void)?
    var onStop: ((String) -> Void)?
    var onStopAll: (() -> Void)?
    var onHangUp: ((String) -> Void)?
    /// Builds each launch's plan first, as the terminal pool does, and keeps its arguments.
    var buildsPlans = false
    var plans: [String: [String]] = [:]
    func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws {
        guard let onLaunch else { throw YmuxError.message("Claude needs its interactive terminal to connect") }
        if buildsPlans { plans[session.id] = try await plan().arguments }
        try await onLaunch(session)
    }
    /// What each terminal shows (#405).
    var screens: [String: String] = [:]
    var running: ((String) -> Bool)?
    func isRunning(_ id: String) -> Bool { running?(id) ?? false }
    func screenText(_ id: String) -> String? { screens[id] }
    func stop(_ id: String) { onStop?(id) }
    func hangUp(_ id: String) { if let onHangUp { onHangUp(id) } else { stop(id) } }
    func stopAll() { onStopAll?() }
}

extension Coordinator {
    /// The coordinator's fake terminal backend, installed on first use.
    var fakeTerminals: FakeTerminals {
        if let fake = hostTerminals as? FakeTerminals { return fake }
        let fake = FakeTerminals(); terminals = fake; return fake
    }
}
