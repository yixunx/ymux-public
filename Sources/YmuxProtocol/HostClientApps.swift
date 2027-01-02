import Foundation

/// Inline apps (feature `apps`, #356): direct calls, never queued. An app keeps its state in
/// memory and saves it again with its next change, so a save that fails offline isn't lost
/// while the app is open. The snapshot is read with `attachment` or `managerAttachment`.
extension HostClient {
    public func appState(_ app: HostAPI.AppRef) async throws -> HostAPI.AppState {
        try await call(.appState, app, expecting: 2 * 1024 * 1024)
    }
    public func setAppState(_ app: HostAPI.AppRef, snapshot: String, state: String?) async throws {
        let _: HostAPI.CommandResult = try await call(.appSetState, HostAPI.AppSetState(app: app, snapshot: snapshot, state: state, requestID: UUID().uuidString), expecting: 64 * 1024)
    }
    /// Reloads the app's source on the host and puts the changed entry in the cache, so the
    /// discussion shows the new snapshot (the goal manager's discussion has no event for it).
    @discardableResult public func reloadApp(_ app: HostAPI.AppRef) async throws -> HostAPI.Entry? {
        let result: HostAPI.AppReloaded = try await call(.appReload, HostAPI.AppReload(app: app, requestID: UUID().uuidString), expecting: 1024 * 1024)
        if let entry = result.entry { replaceCachedEntry(entry, goalID: app.goalID) }
        return result.entry
    }
}
