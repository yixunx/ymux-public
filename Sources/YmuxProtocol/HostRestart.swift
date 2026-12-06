import Foundation

/// Restarting the Mac's ymux from the phone (#289; docs/host-api.md, "Restarting the Mac
/// app"). The phone only reaches the running app, so one command makes the app quit through
/// its normal quit and start again from its installed bundle, which is where an install put
/// the new version. Feature `host.restart`; only the Mac app lists it.
extension HostAPI {
    /// `host.restartInfo`: what a restart would do now, for the phone's question.
    public struct RestartInfo: Codable, Sendable, Equatable {
        /// The version this app runs, as About ymux says it: "0.195.0 (build 412)".
        public var running: String
        /// The version installed at the app's place on disk, when it differs from `running`:
        /// an install replaced the bundle and a restart starts it. Nil when they're the same.
        public var installed: String?
        /// The agents a restart interrupts: turns in progress (not ones only waiting for
        /// messages) and Claude Code background tasks, which end with the app.
        public var agents: [RunningAgent]
        /// Something the user should know first, or nil: for example that Codex is disconnected,
        /// so their interruption can't be confirmed.
        public var warning: String?
        /// Why the app can't restart now ("ymux is already quitting"), or nil when it can.
        public var blocker: String?
        public init(running: String, installed: String? = nil, agents: [RunningAgent] = [], warning: String? = nil, blocker: String? = nil) {
            self.running = running; self.installed = installed; self.agents = agents; self.warning = warning; self.blocker = blocker
        }
    }
    /// `host.restart`. `instanceID` is the `hello` of the app the phone means: an app that
    /// started since (a restart already happened) answers `restarted` as a duplicate and
    /// does nothing, so a resent request can't restart it again.
    public struct Restart: Codable, Sendable, Equatable {
        public var instanceID: String; public var requestID: String
        public init(instanceID: String, requestID: String) { self.instanceID = instanceID; self.requestID = requestID }
    }
}

extension HostClient {
    /// What restarting the host's app would do now; nil for a host without `.hostRestart`.
    /// Needs a connection.
    public func restartInfo() async throws -> HostAPI.RestartInfo? {
        guard supports(.hostRestart) else { return nil }
        return try await call(.hostRestartInfo, Empty())
    }
    /// Asks the host's app to quit and start again. Sent at once, never queued or resent:
    /// a restart that runs later by surprise would interrupt agents nobody meant to stop.
    /// The connection closes soon after the answer, and the client reconnects as usual.
    public func restartHost() async throws -> HostAPI.CommandResult {
        guard supports(.hostRestart), let instanceID = hello?.instanceID else { throw HostAPI.Failure(.unknownMethod, "This Mac's ymux can't be restarted from here") }
        return try await call(.hostRestart, HostAPI.Restart(instanceID: instanceID, requestID: UUID().uuidString))
    }
}
