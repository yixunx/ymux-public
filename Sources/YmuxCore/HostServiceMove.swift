import Foundation
import YmuxProtocol

/// `move.*` (feature `goal.move`, #307; docs/goal-handover.md): the remote host's side of a
/// move the Mac drives, as source or target. Each method maps to the coordinator's own.
enum HostMoveRequest: Sendable {
    case preflight(HostAPI.GoalRef), probe(HostAPI.MoveProbe), begin(HostAPI.MoveBegin), status(HostAPI.MoveRef), decide(HostAPI.MoveDecision)
    case read(HostAPI.MoveRead), commit(HostAPI.MoveCommit), offer(HostAPI.MoveOffer), write(HostAPI.MoveChunk)
    case importMove(HostAPI.MoveRef), activate(HostAPI.MoveRef), cancel(HostAPI.MoveRef)

    init(_ method: HostAPI.Method, data: Data, decoder: JSONDecoder) throws {
        func params<P: Decodable>(_ type: P.Type) throws -> P { try decoder.decode(HostRequestParams<P>.self, from: data).params }
        switch method {
        case .movePreflight: self = .preflight(try params(HostAPI.GoalRef.self))
        case .moveProbe: self = .probe(try params(HostAPI.MoveProbe.self))
        case .moveBegin: self = .begin(try params(HostAPI.MoveBegin.self))
        case .moveStatus: self = .status(try params(HostAPI.MoveRef.self))
        case .moveDecide: self = .decide(try params(HostAPI.MoveDecision.self))
        case .moveRead: self = .read(try params(HostAPI.MoveRead.self))
        case .moveCommit: self = .commit(try params(HostAPI.MoveCommit.self))
        case .moveOffer: self = .offer(try params(HostAPI.MoveOffer.self))
        case .moveWrite: self = .write(try params(HostAPI.MoveChunk.self))
        case .moveImport: self = .importMove(try params(HostAPI.MoveRef.self))
        case .moveActivate: self = .activate(try params(HostAPI.MoveRef.self))
        case .moveCancel: self = .cancel(try params(HostAPI.MoveRef.self))
        default: throw HostAPI.Failure(.unknownMethod, "Not a move method")
        }
    }
}

extension HostService {
    func move(_ request: HostMoveRequest) async throws -> any Encodable & Sendable {
        guard acceptsMoves else { throw HostAPI.Failure(.rejected, "This host doesn't take part in moving goals") }
        func rejected(_ body: () throws -> HostAPI.MoveStatus) throws -> HostAPI.MoveStatus {
            do { return try body() } catch let failure as HostAPI.Failure { throw failure } catch { throw HostAPI.Failure(.rejected, error.localizedDescription) }
        }
        switch request {
        case .preflight(let ref):
            guard model.state.goals?.contains(where: { $0.id == ref.goalID }) == true else { throw HostAPI.Failure(.notFound, "No goal \(ref.goalID)") }
            return await model.movePreflight(ref.goalID)
        case .probe(let p): return await model.probeGoalMove(p)
        case .begin(let p):
            guard UUID(uuidString: p.moveID) != nil else { throw HostAPI.Failure(.badRequest, "moveID must be a UUID") }
            if model.goalMove(p.moveID) == nil {
                let preflight = await model.movePreflight(p.goalID)
                let blockers = preflight.blockers + GoalMoveGit.checkoutBlockers(preflight.checkouts, fullRepositories: p.fullRepositories)
                guard blockers.isEmpty else { throw HostAPI.Failure(.rejected, blockers.joined(separator: "\n")) }
            }
            return try rejected { try model.beginGoalMove(p.goalID, moveID: p.moveID, peerHostID: p.peerHostID, peerName: p.peerName, interrupt: p.interrupt, fullRepositories: p.fullRepositories) }
        case .status(let ref): return model.goalMoveStatus(ref.moveID)
        case .decide(let p): return try rejected { try model.decideGoalMove(p.moveID, proceed: p.proceed, interrupt: p.interrupt) }
        case .read(let p):
            do { return try model.readGoalMoveFile(p.moveID, path: p.path, offset: p.offset) } catch { throw HostAPI.Failure(.notFound, error.localizedDescription) }
        case .commit(let p):
            let status = try rejected { try model.commitGoalMove(p.moveID, digest: p.digest) }
            // The Mac starts the goal once this answers: not before this host's agents are gone.
            do { try await model.awaitMovedAgentsStopped(p.moveID) } catch { throw HostAPI.Failure(.rejected, error.localizedDescription) }
            return status
        case .offer(let p):
            guard UUID(uuidString: p.moveID) != nil else { throw HostAPI.Failure(.badRequest, "moveID must be a UUID") }
            return try rejected { try model.offerGoalMove(p) }
        case .write(let p):
            do { return try model.writeGoalMoveFile(p) } catch { throw HostAPI.Failure(.rejected, error.localizedDescription) }
        case .importMove(let ref): return try rejected { try model.startGoalMoveImport(ref.moveID) }
        case .activate(let ref): return try rejected { try model.activateGoalMove(ref.moveID) }
        case .cancel(let ref): return try rejected { try model.cancelGoalMove(ref.moveID) }
        }
    }
}
