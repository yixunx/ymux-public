import Foundation

/// Local tasks (feature `goal.localTasks`, #313; docs/local-tasks.md): direct calls, never
/// queued. The Mac's `LocalTaskRunner` keeps its own record of each request it acts on and
/// repeats a call by `taskID` after a lost answer, a reconnect or a restart.
extension HostClient {
    public func localTasks() async throws -> HostAPI.LocalTasks { try await call(.localTaskList, Empty(), expecting: 4 * 1024 * 1024) }
    public func claimLocalTask(_ claim: HostAPI.LocalTaskClaim) async throws -> HostAPI.LocalTaskResult { try await call(.localTaskClaim, claim, expecting: 256 * 1024) }
    public func completeLocalTask(_ completion: HostAPI.LocalTaskCompletion) async throws -> HostAPI.LocalTaskResult { try await call(.localTaskComplete, completion, expecting: 256 * 1024) }
    public func declineLocalTask(_ refusal: HostAPI.LocalTaskRefusal) async throws -> HostAPI.LocalTaskResult { try await call(.localTaskDecline, refusal, expecting: 256 * 1024) }
    public func cancelLocalTask(_ refusal: HostAPI.LocalTaskRefusal) async throws -> HostAPI.LocalTaskResult { try await call(.localTaskCancel, refusal, expecting: 256 * 1024) }
}
