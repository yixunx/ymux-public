import Foundation

/// Moving a goal (feature `goal.move`, #307): direct calls, never queued. The Mac's
/// `GoalMover` repeats them by `moveID` after a lost answer or a reconnect.
extension HostClient {
    public func movePreflight(_ goalID: String) async throws -> HostAPI.MovePreflight { try await call(.movePreflight, HostAPI.GoalRef(goalID: goalID)) }
    public func moveProbe(_ probe: HostAPI.MoveProbe) async throws -> HostAPI.MoveProbeResult { try await call(.moveProbe, probe, expecting: 1024 * 1024, timeout: 180) }
    public func moveBegin(_ begin: HostAPI.MoveBegin) async throws -> HostAPI.MoveStatus { try await call(.moveBegin, begin, timeout: 180) }
    public func moveStatus(_ moveID: String) async throws -> HostAPI.MoveStatus { try await call(.moveStatus, HostAPI.MoveRef(moveID: moveID), expecting: 1024 * 1024) }
    public func moveDecide(_ decision: HostAPI.MoveDecision) async throws -> HostAPI.MoveStatus { try await call(.moveDecide, decision) }
    public func moveRead(_ read: HostAPI.MoveRead) async throws -> HostAPI.MoveChunk { try await call(.moveRead, read, expecting: HostAPI.MoveChunk.maximumLength * 4 / 3 + 4096) }
    public func moveCommit(_ commit: HostAPI.MoveCommit) async throws -> HostAPI.MoveStatus { try await call(.moveCommit, commit) }
    public func moveOffer(_ offer: HostAPI.MoveOffer) async throws -> HostAPI.MoveStatus { try await call(.moveOffer, offer) }
    public func moveWrite(_ chunk: HostAPI.MoveChunk) async throws -> HostAPI.MoveWritten { try await call(.moveWrite, chunk) }
    public func moveImport(_ moveID: String) async throws -> HostAPI.MoveStatus { try await call(.moveImport, HostAPI.MoveRef(moveID: moveID)) }
    public func moveActivate(_ moveID: String) async throws -> HostAPI.MoveStatus { try await call(.moveActivate, HostAPI.MoveRef(moveID: moveID)) }
    public func moveCancel(_ moveID: String) async throws -> HostAPI.MoveStatus { try await call(.moveCancel, HostAPI.MoveRef(moveID: moveID)) }
}
