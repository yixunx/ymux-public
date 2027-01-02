import Foundation
import YmuxProtocol

extension RemoteHost {
    public var artifactEditsUnavailable: String? {
        guard link == .connected else { return "Reconnect to \(config.name) to pin or remove its artifacts." }
        guard hello?.supports(.artifactsEdit) == true else {
            return "Update ymuxd on \(config.name) to pin or remove its artifacts (Settings → Remote Hosts)."
        }
        return nil
    }

    public func editAppArtifact(_ edit: HostAPI.AppArtifactEdit) async throws {
        if let reason = artifactEditsUnavailable { throw YmuxError.message(reason) }
        let result = try await client.editAppArtifact(edit)
        await awaitArtifactEcho(edit.goalID, revision: result.goalRevision)
    }

    public func setGoalArtifactPinned(_ goalID: String, artifactID: String, pinned: Bool, expectedRevision: Int) async throws {
        if let reason = artifactEditsUnavailable { throw YmuxError.message(reason) }
        let result = try await client.pinArtifact(.init(goalID: goalID, artifactID: artifactID, pinned: pinned, expectedRevision: expectedRevision))
        await awaitArtifactEcho(goalID, revision: result.goalRevision)
    }

    public func removeGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int) async throws -> UUID {
        if let reason = artifactEditsUnavailable { throw YmuxError.message(reason) }
        let result = try await client.removeArtifact(.init(goalID: goalID, artifactID: artifactID, expectedRevision: expectedRevision))
        guard let token = result.undoToken else { throw YmuxError.message("The host removed the artifact without an undo token.") }
        await awaitArtifactEcho(goalID, revision: result.goalRevision)
        return token
    }

    public func undoGoalArtifactRemoval(_ goalID: String, token: UUID) async throws {
        if let reason = artifactEditsUnavailable { throw YmuxError.message(reason) }
        let result = try await client.undoArtifactRemoval(.init(goalID: goalID, token: token))
        await awaitArtifactEcho(goalID, revision: result.goalRevision)
    }

    private func awaitArtifactEcho(_ goalID: String, revision: Int) async {
        await awaitWorkspaceEcho { view in
            (view.state.goals?.first { $0.id == goalID }?.revision ?? -1) >= revision
        }
    }
}
