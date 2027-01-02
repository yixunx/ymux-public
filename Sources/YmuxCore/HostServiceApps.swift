import Foundation
import YmuxProtocol

/// Inline apps over the host API (feature `apps`, #356; docs/host-api.md, "Inline apps"). The
/// snapshot itself is read with `goal.attachment` or `manager.attachment`, which allow an agent's
/// entry's snapshots; these read and write the state beside it and reload the source. Every refusal for an app that isn't there is `not_found`.
extension HostService {
    private func appRef(_ app: HostAPI.AppRef) throws -> InlineApp.Ref {
        guard let ref = app.ref, (0..<InlineApp.maximumAppsPerEntry).contains(ref.index) else { throw HostAPI.Failure(.badRequest, "Name a discussion app") }
        if case .goal(let id) = ref.surface, model.state.goals?.contains(where: { $0.id == id }) != true { throw HostAPI.Failure(.notFound, "No goal \(id)") }
        if ref.artifactID != nil, !features.contains(HostAPI.Feature.artifactsApps.rawValue) {
            throw HostAPI.Failure(.unknownMethod, "Update the host to use apps in Artifacts")
        }
        return ref
    }
    private func appMissing<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let error as InlineAppError { throw HostAPI.Failure(.notFound, error.message) }
    }

    func appState(_ app: HostAPI.AppRef) throws -> HostAPI.AppState {
        let ref = try appRef(app)
        return try appMissing {
            let found = try model.inlineAppEntry(ref)
            return HostAPI.AppState(revision: revision, snapshot: found.snapshot, state: try model.inlineAppStateNow(ref))
        }
    }

    func appSetState(_ p: HostAPI.AppSetState) throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        let ref = try appRef(p.app)
        if let state = p.state, !InlineApp.validState(state) { throw HostAPI.Failure(.badRequest, "An app's state must be JSON of at most 256 KiB") }
        try appMissing { try model.setInlineAppStateNow(ref, snapshot: p.snapshot, state: p.state) }
        return HostAPI.CommandResult(outcome: "saved", duplicate: false, goalID: ref.surface.goalID)
    }

    /// A source that's gone or no longer allowed is `rejected` with the reason, so the user sees it.
    func appReload(_ p: HostAPI.AppReload) throws -> HostAPI.AppReloaded {
        _ = try requestID(p.requestID)
        let ref = try appRef(p.app)
        _ = try appMissing { try model.inlineAppEntry(ref) }
        let entry = try model.reloadInlineAppNow(ref)
        return HostAPI.AppReloaded(revision: revision, entry: entry.map(Self.wireEntry), snapshot: try model.inlineAppEntry(ref).snapshot)
    }
}
