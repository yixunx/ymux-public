import Foundation

extension HostAPI {
    /// Edit the label or the finished flag. The host retains the app's identity.
    public struct AppArtifactEdit: Codable, Sendable {
        public var goalID: String
        public var artifactID: String
        public var expectedRevision: Int
        public var title: String?
        public var detail: String?
        public var finished: Bool?
        public init(goalID: String, artifactID: String, expectedRevision: Int, title: String? = nil, detail: String? = nil, finished: Bool? = nil) {
            self.goalID = goalID; self.artifactID = artifactID; self.expectedRevision = expectedRevision
            self.title = title; self.detail = detail; self.finished = finished
        }
    }

    public struct ArtifactPin: Codable, Sendable {
        public var goalID: String
        public var artifactID: String
        public var pinned: Bool
        public var expectedRevision: Int
        public init(goalID: String, artifactID: String, pinned: Bool, expectedRevision: Int) {
            self.goalID = goalID; self.artifactID = artifactID; self.pinned = pinned; self.expectedRevision = expectedRevision
        }
    }

    public struct ArtifactRemoval: Codable, Sendable {
        public var goalID: String
        public var artifactID: String
        public var expectedRevision: Int
        public init(goalID: String, artifactID: String, expectedRevision: Int) {
            self.goalID = goalID; self.artifactID = artifactID; self.expectedRevision = expectedRevision
        }
    }

    public struct ArtifactUndo: Codable, Sendable {
        public var goalID: String
        public var token: UUID
        public init(goalID: String, token: UUID) { self.goalID = goalID; self.token = token }
    }

    public struct ArtifactMutation: Codable, Sendable {
        public var goalRevision: Int
        public var undoToken: UUID?
        public init(goalRevision: Int, undoToken: UUID? = nil) { self.goalRevision = goalRevision; self.undoToken = undoToken }
    }
}

extension HostClient {
    public func editAppArtifact(_ edit: HostAPI.AppArtifactEdit) async throws -> HostAPI.ArtifactMutation {
        guard supports(.artifactsApps) else { throw HostAPI.Failure(.unknownMethod, "Update ymuxd to edit apps in Artifacts.") }
        return try await editArtifact(.goalEditAppArtifact, edit)
    }

    public func pinArtifact(_ pin: HostAPI.ArtifactPin) async throws -> HostAPI.ArtifactMutation {
        try await editArtifact(.goalPinArtifact, pin)
    }

    public func removeArtifact(_ removal: HostAPI.ArtifactRemoval) async throws -> HostAPI.ArtifactMutation {
        try await editArtifact(.goalRemoveArtifact, removal)
    }

    public func undoArtifactRemoval(_ undo: HostAPI.ArtifactUndo) async throws -> HostAPI.ArtifactMutation {
        try await editArtifact(.goalUndoArtifactRemoval, undo)
    }

    private func editArtifact(_ method: HostAPI.Method, _ payload: some Encodable & Sendable) async throws -> HostAPI.ArtifactMutation {
        guard supports(.artifactsEdit) else { throw HostAPI.Failure(.unknownMethod, "Update ymuxd to pin or remove artifacts.") }
        return try await call(method, payload)
    }
}
