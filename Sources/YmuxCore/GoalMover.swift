import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// Drives moves between this Mac and its remote hosts (#307; docs/goal-handover.md).
///
/// The Mac is the only side connected to the other, so it drives every move, as source or
/// target. Each step reads its own record and the remote's (`move.status`) and does the
/// next thing, so the same loop starts a move, resumes it after either side restarted or
/// the connection dropped, and finishes a cancel: the records alone say where it is.
@MainActor public final class GoalMover: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()  // Combine synthesizes this on macOS
    #endif
    /// What the goal page and the sidebar show about a move this Mac drives.
    public struct Progress: Equatable {
        public var moveID: String
        public var goalID: String
        /// The remote host's ID in Settings.
        public var hostID: String
        public var toRemote: Bool
        /// What it's doing, in the user's words.
        public var status: String
        /// Bytes sent or received of the package, while it transfers.
        public var transferred: Int64?
        public var total: Int64?
        /// Deliveries whose outcome is unknown, while it waits for Move Anyway or Cancel.
        public var decision: [String]?
        /// Why it stopped; Retry or Cancel.
        public var error: String?
        /// The stop interrupts turns instead of waiting for them.
        public var interrupting: Bool
        /// Cancel would no longer undo it (the source has handed it over).
        public var committed: Bool
    }
    @Published public private(set) var progress: [String: Progress] = [:]
    public let local: Coordinator
    let hosts: () -> [RemoteHost]
    /// This Mac's name, as the remote host shows it ("Moved here from …").
    public var localName: String
    /// How long the loop waits between looks at a stage that's still running.
    var poll: UInt64 = 500_000_000
    private var tasks: [String: Task<Void, Never>] = [:]
    /// For crash checks (`ymux-probe --goal-move --phase die`): stop driving right before the
    /// handover, as if this Mac died there.
    public var haltBeforeHandover = false
    private var uploaded: Set<String> = []

    public init(local: Coordinator, localName: String, hosts: @escaping () -> [RemoteHost]) {
        self.local = local; self.localName = localName; self.hosts = hosts
    }
    var localHostID: String { HostService.hostID(in: local.directory) }
    func host(_ id: String) -> RemoteHost? { hosts().first { $0.config.id == id } }
    /// The progress of a move of `goalID`, on either side.
    public func progress(ofGoal goalID: String) -> Progress? { progress.values.first { $0.goalID == goalID } }

    // MARK: Starting

    /// What a move of a local goal to `host` would do: this Mac's preflight and what the host has.
    public func preflight(localGoal goalID: String, to host: RemoteHost) async throws -> (HostAPI.MovePreflight, HostAPI.MoveProbeResult) {
        try requireMoves(host)
        var preflight = await local.movePreflight(goalID)
        if preflight.providers.contains("agy"), host.hello?.supports(.agyHarness) != true { throw YmuxError.message("Update ymuxd on \(host.config.name) to move Antigravity goals.") }
        if preflight.providers.contains("pi"), host.hello?.supports(.piHarness) != true { throw YmuxError.message("Update ymuxd on \(host.config.name) to move goals with Pi history.") }
        let probe = try await host.client.moveProbe(repositoryProbe(preflight))
        if preflight.providers.contains("agy"), !probe.providers.contains("agy") { preflight.blockers.append(AgyCatalog.moveUnavailable) }
        preflight.blockers += GoalMoveGit.checkoutBlockers(preflight.checkouts, fullRepositories: probe.fullRepositories(for: preflight.checkouts))
        return (preflight, probe)
    }
    /// What a move of `host`'s goal to this Mac would do: the host's preflight and what this Mac has.
    public func preflight(remoteGoal goalID: String, on host: RemoteHost) async throws -> (HostAPI.MovePreflight, HostAPI.MoveProbeResult) {
        try requireMoves(host)
        var preflight = try await host.client.movePreflight(goalID)
        let probe = await local.probeGoalMove(repositoryProbe(preflight))
        if preflight.checkouts.contains(where: { $0.problem == nil && $0.partialClone == nil }) {
            preflight.blockers.append("Update ymuxd on \(host.config.name) to move goals with Git checkouts.")
        }
        if preflight.providers.contains("agy"), !probe.providers.contains("agy") { preflight.blockers.append(AgyCatalog.moveUnavailable) }
        preflight.blockers += GoalMoveGit.checkoutBlockers(preflight.checkouts, fullRepositories: probe.fullRepositories(for: preflight.checkouts))
        if local.state.goals?.contains(where: { $0.id == goalID && $0.move?.stage != .moved }) == true { preflight.blockers.append("This Mac already has this goal.") }
        return (preflight, probe)
    }
    private func repositoryProbe(_ preflight: HostAPI.MovePreflight) -> HostAPI.MoveProbe {
        let checkouts = preflight.checkouts.filter { $0.problem == nil && !$0.repository.isEmpty }
        return HostAPI.MoveProbe(repositories: checkouts.map(\.repository), projects: preflight.projects, providers: preflight.providers,
                                 origins: checkouts.filter { $0.hasOrigin == true }.map(\.repository))
    }
    func requireMoves(_ host: RemoteHost) throws {
        guard host.link == .connected else { throw YmuxError.message("\(host.config.name) isn't connected. Moving a goal needs both hosts online.") }
        guard host.hello?.supports(.goalMove) == true else { throw YmuxError.message("Update ymuxd on \(host.config.name) to move goals.") }
    }

    /// Moves a local goal to `host`.
    @discardableResult public func moveToRemote(_ goalID: String, host: RemoteHost, interrupt: Bool, fullRepositories: [String]) throws -> String {
        try requireMoves(host)
        if host.hello?.supports(.agyHarness) != true {
            let tree = try local.moveTree(goalID)
            if tree.goals.contains(where: \.usesAgy) || tree.sessions.contains(where: \.hasAgyHistory) {
                throw YmuxError.message("Update ymuxd on \(host.config.name) to move Antigravity goals.")
            }
        }
        if host.hello?.supports(.piHarness) != true, try local.moveTree(goalID).sessions.contains(where: \.hasPiHistory) { throw YmuxError.message("Update ymuxd on \(host.config.name) to move goals with Pi history.") }
        let moveID = UUID().uuidString
        try local.beginGoalMove(goalID, moveID: moveID, peerHostID: host.config.id, peerName: host.config.name, interrupt: interrupt, fullRepositories: fullRepositories)
        start(moveID)
        return moveID
    }
    /// Moves `host`'s goal to this Mac. The user chose it here: a remote host can't push one in.
    @discardableResult public func moveToLocal(_ goalID: String, host: RemoteHost, interrupt: Bool, fullRepositories: [String]) throws -> String {
        try requireMoves(host)
        let moveID = UUID().uuidString
        try local.recordIncomingMove(moveID, goalID: goalID, peerHostID: host.config.id, peerName: host.config.name, interrupt: interrupt, fullRepositories: fullRepositories)
        start(moveID)
        return moveID
    }

    // MARK: The user's choices

    public func moveAnyway(_ moveID: String) { choose(moveID, proceed: true, interrupt: nil) }
    public func interruptNow(_ moveID: String) { choose(moveID, proceed: nil, interrupt: true) }
    private func choose(_ moveID: String, proceed: Bool?, interrupt: Bool?) {
        guard let move = local.goalMove(moveID) else { return }
        Task { @MainActor in
            do {
                if move.role == .source { _ = try local.decideGoalMove(moveID, proceed: proceed, interrupt: interrupt) }
                else if let host = host(move.peerHostID) { _ = try await host.client.moveDecide(HostAPI.MoveDecision(moveID: moveID, proceed: proceed, interrupt: interrupt)) }
                if interrupt == true { progress[moveID]?.interrupting = true }
                start(moveID)
            } catch { fail(moveID, error) }
        }
    }
    /// Cancels a move that hasn't been handed over. A move from a host into this Mac that this
    /// Mac has imported is cancelled only once the host confirms, since it might have handed over.
    public func cancel(_ moveID: String) async throws {
        guard let move = local.goalMove(moveID) else { return }
        tasks.removeValue(forKey: moveID)?.cancel()
        let host = host(move.peerHostID)
        switch move.role {
        case .source:
            try local.cancelGoalMove(moveID)
            do { _ = try await host?.client.moveCancel(moveID) } catch { local.updateMove(moveID) { $0.peerNeedsCancel = true }; try? local.persist("goal.move_cancel_pending") }
        case .target:
            if move.stage == .imported {
                guard let host, host.link == .connected else { throw YmuxError.message("\(move.peerName) isn't connected, and it may already have handed the goal over. Cancel once it's back.") }
                let status = try await host.client.moveCancel(moveID)
                guard [.cancelled, .none].contains(status.stage) else { start(moveID); throw YmuxError.message("\(move.peerName) has already handed the goal over; it continues here.") }
            } else {
                do { _ = try await host?.client.moveCancel(moveID) } catch { local.updateMove(moveID) { $0.peerNeedsCancel = true } }
            }
            try local.cancelGoalMove(moveID)
        }
        progress[moveID] = nil
        if local.goalMove(moveID)?.peerNeedsCancel == true { start(moveID) }
    }
    /// Stops driving a move without changing its records, as quitting does; `resumeAll` picks it up.
    func stopDriving(_ moveID: String) { tasks.removeValue(forKey: moveID)?.cancel() }
    /// Starts again after an error.
    public func retry(_ moveID: String) {
        local.updateMove(moveID) { $0.error = nil }
        progress[moveID]?.error = nil
        start(moveID)
    }

    /// Picks up every unfinished move, at launch and when a host connects.
    public func resumeAll() {
        for move in local.state.goalMoves ?? [] where needsDriving(move) && tasks[move.id] == nil && progress[move.id]?.error == nil { start(move.id) }
    }
    func needsDriving(_ move: GoalMove) -> Bool {
        !move.stage.isFinal || (move.stage == .committed && move.peerActivated != true) || move.peerNeedsCancel == true || (move.role == .target && move.stage == .active && move.orderFixed != true)
    }

    // MARK: The loop

    func start(_ moveID: String) {
        guard tasks[moveID] == nil, let move = local.goalMove(moveID) else { return }
        let target = move.role == .source
        if progress[moveID] == nil {
            progress[moveID] = Progress(moveID: moveID, goalID: move.rootGoalID, hostID: move.peerHostID, toRemote: target, status: "Starting", decision: nil, error: nil,
                                        interrupting: move.interrupt, committed: move.stage == .committed)
        }
        tasks[moveID] = Task { @MainActor [weak self] in
            await self?.drive(moveID)
            self?.tasks[moveID] = nil
        }
    }
    private func drive(_ moveID: String) async {
        while !Task.isCancelled {
            guard let move = local.goalMove(moveID) else { progress[moveID] = nil; return }
            guard let host = host(move.peerHostID) else { fail(moveID, YmuxError.message("\(move.peerName) isn't in Settings → Remote hosts any more.")); return }
            if host.link != .connected {
                note(moveID, "Waiting for \(move.peerName) to connect")
                try? await Task.sleep(nanoseconds: poll * 2)
                continue
            }
            do {
                if try await step(move, host) { finished(moveID); return }
            } catch let error as HostClient.ClientError {
                _ = error
                try? await Task.sleep(nanoseconds: poll * 2)
            } catch {
                fail(moveID, error); return
            }
        }
    }
    private func finished(_ moveID: String) {
        progress[moveID] = nil
    }
    private func fail(_ moveID: String, _ error: Error) {
        progress[moveID]?.error = error.localizedDescription
        local.updateMove(moveID) { $0.error = error.localizedDescription }
        local.saveUI()
    }
    private func note(_ moveID: String, _ status: String, decision: [String]? = nil, transferred: Int64? = nil, total: Int64? = nil) {
        guard var p = progress[moveID] else { return }
        p.status = status; p.decision = decision; p.transferred = transferred; p.total = total
        p.committed = local.goalMove(moveID).map { $0.stage == .committed || ($0.role == .target && $0.stage == .active) } ?? false
        if progress[moveID] != p { progress[moveID] = p }
    }
    struct RemoteFailure: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// One step; true when nothing more is left to do for the move.
    private func step(_ move: GoalMove, _ host: RemoteHost) async throws -> Bool {
        let client = host.client, id = move.id
        switch (move.role, move.stage) {
        // This Mac is the source.
        case (.source, .stopping):
            let status = local.goalMoveStatus(id)
            if let error = status.error { throw RemoteFailure(message: error) }
            note(id, status.waitingFor.first ?? "Stopping the goal's agents")
            try await Task.sleep(nanoseconds: poll)
            return false
        case (.source, .needsDecision):
            note(id, "Some deliveries may not have arrived", decision: move.decision)
            try await Task.sleep(nanoseconds: poll)
            return false
        case (.source, .packed):
            guard let files = move.files, let digest = move.digest else { throw YmuxError.message("The package is missing") }
            var remote = try await client.moveStatus(id)
            if let error = remote.error, remote.waitingFor.isEmpty, remote.stage == .receiving, uploaded.contains(id) { uploaded.remove(id); throw RemoteFailure(message: "\(move.peerName) couldn't import the goal: " + error) }
            switch remote.stage {
            case .none, .receiving:
                if remote.waitingFor.contains("Importing") { note(id, "\(move.peerName) is importing the goal"); try await Task.sleep(nanoseconds: poll); return false }
                if remote.stage == .none || remote.digest != digest || !uploaded.contains(id) {
                    remote = try await client.moveOffer(HostAPI.MoveOffer(moveID: id, peerHostID: localHostID, peerName: localName, files: files, digest: digest))
                    try await upload(move, files: files, client: client)
                    uploaded.insert(id)
                }
                _ = try await client.moveImport(id)
                note(id, "\(move.peerName) is importing the goal")
                return false
            case .imported:
                if haltBeforeHandover { return true }
                note(id, "Handing over")
                try local.commitGoalMove(id, digest: digest)
                try await local.awaitMovedAgentsStopped(id)
                placeInSidebar(move, toRemote: true)
                return false
            default: throw YmuxError.message("\(move.peerName) says this move is \(remote.stage.rawValue), which this Mac didn't expect.")
            }
        case (.source, .committed):
            note(id, "Starting the goal on \(move.peerName)")
            try await local.awaitMovedAgentsStopped(id)
            let status = try await client.moveActivate(id)
            guard status.stage == .active else { throw YmuxError.message("\(move.peerName) didn't start the goal (\(status.stage.rawValue))") }
            local.updateMove(id) { $0.peerActivated = true }
            try local.persist("goal.move_peer_activated")
            return true
        case (.source, .cancelled), (.target, .discarded):
            if move.peerNeedsCancel == true {
                _ = try await client.moveCancel(id)
                local.updateMove(id) { $0.peerNeedsCancel = nil }
                try local.persist("goal.move_peer_cancelled")
            }
            return true
        // This Mac is the target.
        case (.target, .receiving):
            let remote = try await client.moveStatus(id)
            switch remote.stage {
            case .none:
                // Not begun there yet (or this Mac restarted before it heard back): begin, by the same ID.
                note(id, "Asking \(move.peerName) to stop the goal")
                _ = try await client.moveBegin(HostAPI.MoveBegin(moveID: id, goalID: move.rootGoalID, peerHostID: localHostID, peerName: localName, interrupt: move.interrupt, fullRepositories: move.fullRepositories ?? []))
                return false
            case .stopping:
                if let error = remote.error { throw RemoteFailure(message: "\(move.peerName): " + error) }
                note(id, remote.waitingFor.first.map { "\(move.peerName): " + $0 } ?? "\(move.peerName) is stopping the goal's agents")
                try await Task.sleep(nanoseconds: poll)
                return false
            case .needsDecision:
                note(id, "Some deliveries may not have arrived", decision: remote.decision)
                try await Task.sleep(nanoseconds: poll)
                return false
            case .packed:
                guard let files = remote.files, let digest = remote.digest else { throw YmuxError.message("\(move.peerName) sent no package") }
                if move.digest != digest { try local.offerGoalMove(HostAPI.MoveOffer(moveID: id, peerHostID: move.peerHostID, peerName: move.peerName, files: files, digest: digest)) }
                try await download(move, files: files, client: client)
                note(id, "Importing")
                try await local.importGoalMove(id)
                return false
            case .cancelled:
                try local.cancelGoalMove(id)
                return true
            default: throw YmuxError.message("\(move.peerName) says this move is \(remote.stage.rawValue), which this Mac didn't expect.")
            }
        case (.target, .imported):
            let remote = try await client.moveStatus(id)
            switch remote.stage {
            case .packed:
                if haltBeforeHandover { return true }
                note(id, "Handing over")
                guard let digest = move.digest else { throw YmuxError.message("No package") }
                _ = try await client.moveCommit(HostAPI.MoveCommit(moveID: id, digest: digest))
                return false
            case .committed:
                note(id, "Starting the goal here")
                // Committing again waits until its agents have exited there, if it hadn't yet.
                if let digest = move.digest { _ = try await client.moveCommit(HostAPI.MoveCommit(moveID: id, digest: digest)) }
                try local.activateGoalMove(id)
                return false
            case .cancelled, .none:
                try local.cancelGoalMove(id)
                return true
            default: throw YmuxError.message("\(move.peerName) says this move is \(remote.stage.rawValue), which this Mac didn't expect.")
            }
        case (.target, .active):
            placeInSidebar(move, toRemote: false)
            local.updateMove(id) { $0.orderFixed = true }
            try? local.persist("goal.move_finished")
            return true
        default:
            return true
        }
    }

    /// Sends the package's files. A file is sent from its start: a repeated write replaces it.
    private func upload(_ move: GoalMove, files: [HostAPI.MoveFile], client: HostClient) async throws {
        let total = files.reduce(0) { $0 + $1.size }
        var sent: Int64 = 0
        let package = local.moveFolder(move.id).appendingPathComponent("package")
        for file in files {
            let handle = try FileHandle(forReadingFrom: package.appendingPathComponent(file.path)); defer { try? handle.close() }
            var offset: Int64 = 0
            repeat {
                let data = try handle.read(upToCount: HostAPI.MoveChunk.maximumLength) ?? Data()
                _ = try await client.moveWrite(HostAPI.MoveChunk(moveID: move.id, path: file.path, offset: offset, data: data))
                offset += Int64(data.count); sent += Int64(data.count)
                note(move.id, "Sending to \(move.peerName)", transferred: sent, total: total)
            } while offset < file.size
        }
    }
    /// Fetches the package's files, each from where this Mac's copy ends.
    private func download(_ move: GoalMove, files: [HostAPI.MoveFile], client: HostClient) async throws {
        let total = files.reduce(0) { $0 + $1.size }
        let package = local.moveFolder(move.id).appendingPathComponent("package")
        var received: Int64 = 0
        for file in files {
            let url = package.appendingPathComponent(file.path)
            var offset = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            if offset > file.size { offset = 0 }
            received += offset
            while offset < file.size || (file.size == 0 && !FileManager.default.fileExists(atPath: url.path)) {
                let chunk = try await client.moveRead(HostAPI.MoveRead(moveID: move.id, path: file.path, offset: offset))
                guard chunk.offset == offset, !chunk.data.isEmpty || file.size == 0 else { throw YmuxError.message("\(move.peerName) sent a broken piece of \(file.path)") }
                _ = try local.writeGoalMoveFile(HostAPI.MoveChunk(moveID: move.id, path: file.path, offset: offset, data: chunk.data))
                offset += Int64(chunk.data.count); received += Int64(chunk.data.count)
                note(move.id, "Receiving from \(move.peerName)", transferred: received, total: total)
                if file.size == 0 { break }
            }
        }
    }
    /// The goal keeps its place in this Mac's sidebar order on its new host.
    private func placeInSidebar(_ move: GoalMove, toRemote: Bool) {
        let from = toRemote ? move.rootGoalID : SidebarOrder.key(host: move.peerHostID, goal: move.rootGoalID)
        let to = toRemote ? SidebarOrder.key(host: move.peerHostID, goal: move.rootGoalID) : move.rootGoalID
        // Its group too (#373).
        local.renameGroupedGoalKey(from: from, to: to)
        guard var order = local.state.goalOrder, let index = order.firstIndex(of: from) else { local.saveUI(); return }
        order.removeAll { $0 == to }
        order[order.firstIndex(of: from) ?? index] = to
        local.state.goalOrder = order
        local.saveUI()
    }
}

@MainActor extension Coordinator {
    /// This Mac's record of a move of a remote host's goal here, before the host is asked to stop it.
    func recordIncomingMove(_ moveID: String, goalID: String, peerHostID: String, peerName: String, interrupt: Bool, fullRepositories: [String]) throws {
        var move = GoalMove(id: moveID, role: .target, rootGoalID: goalID, goalIDs: [goalID], sessionIDs: [], peerHostID: peerHostID, peerName: peerName, stage: .receiving)
        move.interrupt = interrupt; move.fullRepositories = fullRepositories
        state.goalMoves = (state.goalMoves ?? []) + [move]
        try persist("goal.move_requested")
    }
}
