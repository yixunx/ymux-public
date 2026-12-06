import Foundation
import YmuxProtocol

/// `localTask.*` (feature `goal.localTasks`, #313; docs/local-tasks.md): the remote host's side of
/// a request its lead made, which the Mac approves and drives. Each method maps to the coordinator's own.
enum HostLocalTaskRequest: Sendable {
    case list, claim(HostAPI.LocalTaskClaim), complete(HostAPI.LocalTaskCompletion), decline(HostAPI.LocalTaskRefusal), cancel(HostAPI.LocalTaskRefusal)

    init(_ method: HostAPI.Method, data: Data, decoder: JSONDecoder) throws {
        func params<P: Decodable>(_ type: P.Type) throws -> P { try decoder.decode(HostRequestParams<P>.self, from: data).params }
        switch method {
        case .localTaskList: self = .list
        case .localTaskClaim: self = .claim(try params(HostAPI.LocalTaskClaim.self))
        case .localTaskComplete: self = .complete(try params(HostAPI.LocalTaskCompletion.self))
        case .localTaskDecline: self = .decline(try params(HostAPI.LocalTaskRefusal.self))
        case .localTaskCancel: self = .cancel(try params(HostAPI.LocalTaskRefusal.self))
        default: throw HostAPI.Failure(.unknownMethod, "Not a local task method")
        }
    }
}

extension HostService {
    func localTask(_ request: HostLocalTaskRequest) throws -> any Encodable & Sendable {
        guard model.offersLocalTasks else { throw HostAPI.Failure(.rejected, "This host doesn't ask a Mac for local tasks") }
        func run(_ body: () throws -> HostAPI.LocalTaskResult) throws -> HostAPI.LocalTaskResult {
            do { return try body() } catch let failure as HostAPI.Failure { throw failure } catch { throw HostAPI.Failure(.rejected, error.localizedDescription) }
        }
        switch request {
        case .list: return HostAPI.LocalTasks(tasks: model.localTaskList())
        case .claim(let p): return try run { try model.claimLocalTask(p) }
        case .complete(let p): return try run { try model.completeLocalTask(p) }
        case .decline(let p): return try run { try model.declineLocalTask(p) }
        case .cancel(let p): return try run { try model.cancelLocalTask(p) }
        }
    }
}
