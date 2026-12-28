import Foundation
import YmuxProtocol

/// Moving a goal tree to or from another host (#307; docs/goal-handover.md).
///
/// Each host keeps a `GoalMove` per move and marks the tree's goals (`Goal.move`). The
/// source freezes the tree (nothing new starts), waits for its turns to end, packs it,
/// and commits only after the target has imported it; the target imports it inert and
/// starts it only once the source has committed. So the goal never runs on both hosts.
public typealias GoalMoveMark = HostAPI.MoveMark

public struct GoalMove: Codable, Identifiable, Equatable {
    public enum Role: String, Codable { case source, target }
    public var id: String
    public var role: Role
    public var rootGoalID: String
    public var goalIDs: [String]
    public var sessionIDs: [String]
    public var peerHostID: String
    public var peerName: String
    public var stage: HostAPI.MoveStage
    /// Source: interrupt running turns instead of waiting for them.
    public var interrupt = false
    /// Source: what the stop still waits for.
    public var waitingFor: [String] = []
    /// Source at needsDecision: deliveries whose outcome is unknown; `proceed` once the user chose Move Anyway.
    public var decision: [String]?
    public var proceed: Bool?
    /// Source: repositories the target lacks, whose bundles carry the whole history.
    public var fullRepositories: [String]?
    /// The package: its files and the manifest's SHA-256.
    public var files: [HostAPI.MoveFile]?
    public var digest: String?
    public var error: String?
    /// The Mac's own bookkeeping as the move's driver: the target has started the goal, a
    /// cancel still has to reach the other host, the sidebar order has been carried over.
    public var peerActivated: Bool?
    public var peerNeedsCancel: Bool?
    public var orderFixed: Bool?
    public var createdAt = Date()
    public var updatedAt = Date()
    public init(id: String, role: Role, rootGoalID: String, goalIDs: [String], sessionIDs: [String], peerHostID: String, peerName: String, stage: HostAPI.MoveStage) {
        self.id = id; self.role = role; self.rootGoalID = rootGoalID; self.goalIDs = goalIDs; self.sessionIDs = sessionIDs
        self.peerHostID = peerHostID; self.peerName = peerName; self.stage = stage
    }
    public var status: HostAPI.MoveStatus {
        HostAPI.MoveStatus(moveID: id, role: role.rawValue, stage: stage, goalIDs: goalIDs, waitingFor: waitingFor, decision: decision, files: files, digest: digest, error: error)
    }
}

/// Refused because the goal is moving; nothing was sent, so a caller may send it again later.
struct GoalMoving: LocalizedError, NothingDelivered {
    let message: String
    var errorDescription: String? { message }
}

extension WorkspaceView {
    /// The goal is leaving or arriving: nothing new may start for it here.
    public func goalIsMoving(_ goal: Goal) -> Bool { goal.move.map { $0.stage != .moved } ?? false }
    /// A done stub left behind when the goal moved to another host.
    public func goalMovedAway(_ goal: Goal) -> Bool { goal.move?.stage == .moved }
}

@MainActor extension Coordinator {
    /// The moves this host hasn't finished.
    var activeMoves: [GoalMove] { (state.goalMoves ?? []).filter { !$0.stage.isFinal } }
    public func goalMove(_ id: String) -> GoalMove? { state.goalMoves?.first { $0.id == id } }
    func updateMove(_ id: String, _ change: (inout GoalMove) -> Void) {
        guard let i = state.goalMoves?.firstIndex(where: { $0.id == id }) else { return }
        change(&state.goalMoves![i]); state.goalMoves![i].updatedAt = Date()
    }
    /// The goal mark of a session that's moving, or nil.
    func movingMark(ofSession id: String) -> GoalMoveMark? {
        guard !(state.goalMoves ?? []).isEmpty else { return nil }
        for move in activeMoves where move.sessionIDs.contains(id) {
            if let mark = state.goals?.first(where: { $0.id == move.rootGoalID })?.move, mark.stage != .moved { return mark }
        }
        return nil
    }
    /// Throws when a goal is moving: the user's replies, actions and status changes would be lost.
    func ensureGoalNotMoving(_ goalID: String) throws {
        guard let goal = state.goals?.first(where: { $0.id == goalID }), let mark = goal.move else { return }
        switch mark.stage {
        case .leaving: throw GoalMoving(message: "This goal is moving to \(mark.peerName). Wait until it's there, then reply on \(mark.peerName), or cancel the move.")
        case .arriving: throw GoalMoving(message: "This goal is still arriving from \(mark.peerName). Wait until the move finishes.")
        case .moved: throw GoalMoving(message: "This goal moved to \(mark.peerName). Open it there.")
        }
    }
    func ensureGuideNotMoving(_ guideID: String) throws {
        if let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal] { try ensureGoalNotMoving(goal.id) }
    }
    /// Throws when the session's goal is moving, before any turn starts or message is queued.
    func ensureSessionNotMoving(_ id: String) throws {
        guard let mark = movingMark(ofSession: id) else { return }
        throw GoalMoving(message: mark.stage == .leaving ? "This agent's goal is moving to \(mark.peerName); nothing was sent." : "This agent's goal is arriving from \(mark.peerName); nothing was sent.")
    }

    // MARK: The tree

    /// The goals and sessions a move of `rootID` takes, or why it can't move.
    func moveTree(_ rootID: String) throws -> (goals: [Goal], sessions: [Session]) {
        guard let root = state.goals?.first(where: { $0.id == rootID }) else { throw YmuxError.message("Unknown goal") }
        guard root.parentGoalID == nil else { throw YmuxError.message("Move its top-level goal: subgoals move with it.") }
        let goals = goalFamily(root)
        let ids = Set(goals.map(\.id))
        var sessionIDs = Set(goals.flatMap { goalCanvasSessions($0.id, includeArchived: true).map(\.id) })
        for s in state.sessions where s.coordinatorGoalID.map(ids.contains) == true || s.sideChatGoalID.map(ids.contains) == true || s.goalID.map(ids.contains) == true { sessionIDs.insert(s.id) }
        let sessions = state.sessions.filter { sessionIDs.contains($0.id) }
        return (goals, sessions)
    }
    /// Why the tree can't move now, in the user's words.
    func moveBlockers(_ goals: [Goal], _ sessions: [Session]) -> [String] {
        var blockers: [String] = []
        if goals.contains(where: \.usesAgy) || sessions.contains(where: \.hasAgyHistory) { blockers.append(AgyCatalog.noMove) }
        if let mark = goals.first?.move { blockers.append(mark.stage == .moved ? "This goal already moved to \(mark.peerName)." : "This goal is already moving.") }
        let ids = Set(sessions.map(\.id))
        for goal in goals where !goal.managerID.isEmpty {
            let manager = state.sessions.first { $0.id == goal.managerID }
            if manager == nil || manager?.coordinatorGoalID != goal.id || !ids.contains(goal.managerID) {
                blockers.append("“\(goal.title)” is led by the goal manager, not a lead of its own. Give it its own lead first (⋯ → Give this goal its own lead agent).")
            }
        }
        if sessions.contains(where: { $0.isGoalManager }) { blockers.append("The goal manager can't move with a goal.") }
        // A local task a Mac is working on stays with the goal's host until its result is in (#313).
        blockers += localTaskMoveBlockers(goals)
        return blockers
    }
    /// Turns, questions and deliveries the move has to wait for, by agent.
    func moveWaits(_ sessions: [Session], interrupt: Bool) -> [String] {
        var waits: [String] = []
        for s in sessions where !s.archived {
            let name = "“\(s.title)”"
            if s.activeTurn != nil && !waitingSessionIDs.contains(s.id) { waits.append(interrupt ? "Stopping \(name)'s turn" : "Waiting for \(name) to finish its turn") }
            else if inFlight.contains(s.id) || sendingReviewsTo.contains(s.id) { waits.append("Waiting for a message to \(name) to be delivered") }
            if attention.contains(where: { $0.sessionID == s.id }) && !interrupt { waits.append("\(name) is waiting for your answer") }
            if !interrupt, !(claudeBackgroundTasks[s.id] ?? []).isEmpty { waits.append("\(name) has a background task running") }
            if switchingModels.contains(s.id) { waits.append("\(name) is changing models") }
            if restoringSessionIDs.contains(s.id) { waits.append("\(name) is still being restored") }
        }
        return waits
    }
    /// Deliveries whose outcome isn't known: the lead on the other side would have to check them.
    func moveUnknowns(_ goals: [Goal], _ sessions: [Session]) -> [String] {
        let ids = Set(sessions.map(\.id))
        var unknown: [String] = []
        for s in sessions where !s.archived && s.activity == "Unknown" { unknown.append("“\(s.title)”: \(s.lastOutcome.isEmpty ? "its last turn's outcome is unknown" : s.lastOutcome)") }
        for goal in goals where goal.reviewState == "sending" { unknown.append("“\(goal.title)”: an update to its lead may not have arrived") }
        let messages = (state.supervisorUpdates ?? []).filter { ids.contains($0.managerID) && $0.delivery == "sending" }
        if !messages.isEmpty { unknown.append("\(messages.count) message\(messages.count == 1 ? "" : "s") to the goal's agents may not have arrived") }
        return unknown
    }

    // MARK: Preflight

    /// What moving `goalID` would do, before anything stops.
    public func movePreflight(_ goalID: String) async -> HostAPI.MovePreflight {
        let goals: [Goal], sessions: [Session]
        do { (goals, sessions) = try moveTree(goalID) } catch {
            return HostAPI.MovePreflight(goalID: goalID, goalTitles: [], sessionCount: 0, running: [], checkouts: [], projects: [], providers: [], blockers: [error.localizedDescription])
        }
        let running = agentsRunning(finishing: goalID).map { HostAPI.RunningAgent(sessionID: $0.id, title: $0.title, role: view.runningAgentRole($0, finishing: goalID), activity: view.runningAgentActivity($0)) }
        // git can take seconds in a large checkout: not on the main actor.
        let box = GoalMovePackage.GoalsBox(goals)
        let checkouts = await Task.detached(priority: .userInitiated) { GoalMovePackage.checkoutPaths(box.goals).map { GoalMoveGit.inspect($0) } }.value
        let projects = Array(Set(goals.flatMap { $0.projectIDs ?? [] }.map { URL(fileURLWithPath: $0).lastPathComponent })).sorted()
        let providers = Array(Set(sessions.flatMap { [$0.provider.rawValue] + ($0.conversationHistory ?? []).map(\.provider.rawValue) })).sorted()
        let blockers = moveBlockers(goals, sessions)
        return HostAPI.MovePreflight(goalID: goalID, goalTitles: goals.map(\.title), sessionCount: sessions.filter { !$0.archived }.count, running: running,
                                     checkouts: checkouts, projects: projects, providers: providers, blockers: blockers)
    }

    // MARK: Source

    /// Starts moving `goalID` to `peer`: records the move, freezes the tree and starts the stop.
    /// Repeating it for the same move answers its current status.
    @discardableResult public func beginGoalMove(_ goalID: String, moveID: String, peerHostID: String, peerName: String, interrupt: Bool, fullRepositories: [String] = []) throws -> HostAPI.MoveStatus {
        if let existing = goalMove(moveID) {
            guard existing.role == .source, existing.rootGoalID == goalID else { throw YmuxError.message("This move ID belongs to another move") }
            return existing.status
        }
        let (goals, sessions) = try moveTree(goalID)
        let blockers = moveBlockers(goals, sessions)
        guard blockers.isEmpty else { throw YmuxError.message(blockers.joined(separator: "\n")) }
        let before = state
        var move = GoalMove(id: moveID, role: .source, rootGoalID: goalID, goalIDs: goals.map(\.id), sessionIDs: sessions.map(\.id), peerHostID: peerHostID, peerName: peerName, stage: .stopping)
        move.interrupt = interrupt; move.fullRepositories = fullRepositories
        let mark = GoalMoveMark(moveID: moveID, stage: .leaving, peerName: peerName, peerHostID: peerHostID, status: "Stopping the goal's agents")
        for id in move.goalIDs { if let i = state.goals?.firstIndex(where: { $0.id == id }) { state.goals?[i].move = mark } }
        state.goalMoves = (state.goalMoves ?? []) + [move]
        do { try persist("goal.move_started") } catch { state = before; throw error }
        advanceSourceMove(moveID)
        return goalMove(moveID)?.status ?? move.status
    }
    /// The status, nudging a source's stop along: a host that restarted resumes it here.
    public func goalMoveStatus(_ moveID: String) -> HostAPI.MoveStatus {
        guard let move = goalMove(moveID) else { return HostAPI.MoveStatus(moveID: moveID) }
        if move.role == .source, move.stage == .stopping { advanceSourceMove(moveID) }
        return move.status
    }
    /// At needsDecision, Move Anyway (`proceed`) or Cancel; while stopping, switch to interrupting.
    public func decideGoalMove(_ moveID: String, proceed: Bool?, interrupt: Bool?) throws -> HostAPI.MoveStatus {
        guard let move = goalMove(moveID), move.role == .source else { throw YmuxError.message("Unknown move") }
        if proceed == false { return try cancelGoalMove(moveID) }
        guard !move.stage.isFinal else { return move.status }
        updateMove(moveID) { m in
            if interrupt == true { m.interrupt = true }
            if proceed == true, m.stage == .needsDecision { m.proceed = true; m.stage = .stopping; m.decision = nil }
        }
        try persist("goal.move_decided")
        advanceSourceMove(moveID)
        return goalMove(moveID)?.status ?? move.status
    }
    /// Runs the stop: waits for (or interrupts) the tree's turns, then asks about unknown
    /// deliveries, then packs. One task per move; a host that restarted starts it again.
    func advanceSourceMove(_ moveID: String) {
        guard moveTasks[moveID] == nil else { return }
        moveTasks[moveID] = Task { @MainActor [weak self] in
            defer { self?.moveTasks[moveID] = nil }
            var interrupted: Set<String> = []
            while let self, let move = self.goalMove(moveID), move.role == .source, move.stage == .stopping {
                let sessions = self.state.sessions.filter { move.sessionIDs.contains($0.id) }
                for s in sessions where self.waitingSessionIDs.contains(s.id) {
                    self.finishInboxWait(s.id, reason: "ymux is moving this goal to \(move.peerName). Finish your current step and end your turn; don't start new work. You'll continue there.")
                }
                if move.interrupt {
                    for s in sessions where s.activeTurn != nil && !interrupted.contains(s.id) {
                        interrupted.insert(s.id)
                        try? await self.interrupt(s.id)
                    }
                }
                let waits = self.moveWaits(self.state.sessions.filter { move.sessionIDs.contains($0.id) }, interrupt: move.interrupt)
                if !waits.isEmpty {
                    if waits != move.waitingFor { self.setLeavingStatus(moveID, waits.first ?? "", waiting: waits) }
                    try? await Task.sleep(nanoseconds: self.moveStopPoll)
                    continue
                }
                let goals = (self.state.goals ?? []).filter { move.goalIDs.contains($0.id) }
                let unknown = self.moveUnknowns(goals, sessions)
                if !unknown.isEmpty && move.proceed != true {
                    self.updateMove(moveID) { $0.stage = .needsDecision; $0.decision = unknown; $0.waitingFor = [] }
                    self.setMarkStatus(move, "Some deliveries may not have arrived: decide whether to move anyway")
                    try? self.persist("goal.move_needs_decision")
                    return
                }
                self.setMarkStatus(move, "Packing")
                do {
                    let package = try await self.packGoalMove(moveID)
                    self.updateMove(moveID) { $0.stage = .packed; $0.files = package.files; $0.digest = package.digest; $0.waitingFor = []; $0.error = nil }
                    self.setMarkStatus(move, "Sending to \(move.peerName)")
                    try? self.persist("goal.move_packed")
                } catch {
                    self.updateMove(moveID) { $0.error = "Couldn't pack the goal: " + error.localizedDescription; $0.waitingFor = [] }
                    self.setMarkStatus(move, "Couldn't pack the goal")
                    try? self.persist("goal.move_pack_failed")
                }
                return
            }
        }
    }
    private func setLeavingStatus(_ moveID: String, _ status: String, waiting: [String]) {
        updateMove(moveID) { $0.waitingFor = waiting }
        if let move = goalMove(moveID) { setMarkStatus(move, status) }
        saveUI()
    }
    private func setMarkStatus(_ move: GoalMove, _ status: String) {
        for id in move.goalIDs { if let i = state.goals?.firstIndex(where: { $0.id == id }), state.goals?[i].move?.moveID == move.id { state.goals?[i].move?.status = status } }
    }
    /// A packed file's bytes from `offset`, at most `HostAPI.MoveChunk.maximumLength`.
    public func readGoalMoveFile(_ moveID: String, path: String, offset: Int64) throws -> HostAPI.MoveChunk {
        guard let move = goalMove(moveID), move.role == .source, [.packed, .committed].contains(move.stage),
              let file = move.files?.first(where: { $0.path == path }), HostAPI.MoveFile.isSafePath(path) else { throw YmuxError.message("No such file in this move") }
        guard offset >= 0, offset <= file.size else { throw YmuxError.message("Read past the end of the file") }
        let url = moveFolder(moveID).appendingPathComponent("package").appendingPathComponent(path)
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: Int(min(Int64(HostAPI.MoveChunk.maximumLength), file.size - offset))) ?? Data()
        return HostAPI.MoveChunk(moveID: moveID, path: path, offset: offset, data: data)
    }
    /// The handover: the source gives the goal up. Only after this may the target start it.
    @discardableResult public func commitGoalMove(_ moveID: String, digest: String, now: Date = Date()) throws -> HostAPI.MoveStatus {
        guard let move = goalMove(moveID), move.role == .source else { throw YmuxError.message("Unknown move") }
        if move.stage == .committed { return move.status }
        guard move.stage == .packed else { throw YmuxError.message(move.stage == .cancelled ? "This move was cancelled." : "The goal isn't packed yet.") }
        guard move.digest == digest else { throw YmuxError.message("The other host imported a different package of this goal. Retry the move.") }
        let manifest = try readManifest(moveID)
        let goals = (state.goals ?? []).filter { move.goalIDs.contains($0.id) }
        for goal in goals {
            guard let packed = manifest.goals.first(where: { $0.id == goal.id }), packed.revision == goal.revision,
                  (packed.ledgerEntries ?? []).count == (goal.ledgerEntries ?? []).count else { throw YmuxError.message("“\(goal.title)” changed after it was packed. Retry the move.") }
        }
        let before = state
        let ids = Set(move.sessionIDs)
        let mark = GoalMoveMark(moveID: moveID, stage: .moved, peerName: move.peerName, peerHostID: move.peerHostID, since: now)
        for id in move.goalIDs {
            guard let i = state.goals?.firstIndex(where: { $0.id == id }) else { continue }
            state.goals?[i].move = mark
            if state.goals?[i].status != "done" { state.goals?[i].status = "done"; state.goals?[i].completedAt = now }
            state.goals?[i].snoozedUntil = nil; state.goals?[i].humanActions = []
            state.goals?[i].ledgerEntries?.append(GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: "Moved this goal to \(move.peerName). It continues there.", createdAt: now))
        }
        for i in state.sessions.indices where ids.contains(state.sessions[i].id) {
            state.sessions[i].archived = true; state.sessions[i].hibernatedAt = nil; state.sessions[i].activeTurn = nil; state.sessions[i].activity = "Idle"
            state.sessions[i].goalArchiveRevision = nil
        }
        state.supervisorUpdates?.removeAll { ids.contains($0.managerID) }
        updateMove(moveID) { $0.stage = .committed; $0.error = nil }
        do { try persist("goal.move_committed") } catch { state = before; throw error }
        // The processes the stop ends, so the handover can wait until they're gone (`awaitMovedAgentsStopped`).
        let pty = terminals as? PTYTerminalBackend
        stoppingAfterMove[moveID] = ids.compactMap { id in pty?.process(id).map { process in { process.hasExited } } ?? state.sessions.first { $0.id == id }?.terminalPID.map { pid in { kill(pid, 0) != 0 } } }
        for id in ids {
            cancelInboxWaitIfAny(id)
            terminals?.stop(id); terminalRelays.removeValue(forKey: id)?.stop()
            claudeReady.remove(id); claudePlugins[id] = nil; claudeCommands[id] = nil
            if let session = state.sessions.first(where: { $0.id == id }) { unloadThread(of: session) }
        }
        attention.removeAll { ids.contains($0.sessionID) }
        return goalMove(moveID)?.status ?? move.status
    }
    /// Waits (at most `limit` seconds) until the moved agents' processes on this host have
    /// exited, so the target, which starts them only after this, never overlaps with them.
    /// A process that doesn't exit in time is an error, and the move can be retried (#390).
    public func awaitMovedAgentsStopped(_ moveID: String, limit: TimeInterval = 10) async throws {
        guard let move = goalMove(moveID), move.role == .source else { return }
        let sessions = state.sessions.filter { move.sessionIDs.contains($0.id) && $0.provider.terminalHosted }
        let checks = stoppingAfterMove[moveID] ?? []
        let deadline = Date().addingTimeInterval(limit)
        // The records also cover the Mac, whose processes outlive their surfaces, and a restart.
        while checks.contains(where: { !$0() }) || sessions.contains(where: { !runningAgentProcesses($0).isEmpty }) {
            guard Date() < deadline else {
                let titles = sessions.filter { !runningAgentProcesses($0).isEmpty }.map(\.title)
                throw YmuxError.message("The goal's agents\(titles.isEmpty ? "" : " (" + titles.joined(separator: ", ") + ")") haven't exited here yet, so the goal wasn't started on \(move.peerName). Wait for them to exit or quit them, then retry.")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        stoppingAfterMove[moveID] = nil
    }
    private func cancelInboxWaitIfAny(_ id: String) { if inboxWaits[id] != nil { finishInboxWait(id, reason: "The goal moved to another host") } }

    /// Cancels a move that hasn't been handed over: the source unfreezes the goal, the
    /// target discards its inert copy. Refused once it has.
    @discardableResult public func cancelGoalMove(_ moveID: String) throws -> HostAPI.MoveStatus {
        guard let move = goalMove(moveID) else { return HostAPI.MoveStatus(moveID: moveID) }
        switch (move.role, move.stage) {
        case (_, .cancelled), (_, .discarded): return move.status
        case (.source, .committed): throw YmuxError.message("This goal was already handed over to \(move.peerName); it can't be cancelled any more.")
        case (.target, .active): throw YmuxError.message("This goal has already arrived; it can't be cancelled any more.")
        case (.source, _):
            moveTasks.removeValue(forKey: moveID)?.cancel()
            let before = state
            for id in move.goalIDs { if let i = state.goals?.firstIndex(where: { $0.id == id }), state.goals?[i].move?.moveID == moveID { state.goals?[i].move = nil } }
            updateMove(moveID) { $0.stage = .cancelled; $0.waitingFor = []; $0.decision = nil }
            do { try persist("goal.move_cancelled") } catch { state = before; throw error }
            try? FileManager.default.removeItem(at: moveFolder(moveID).appendingPathComponent("package"))
            scheduleGoalWork(move.rootGoalID)
        case (.target, _):
            try discardImportedMove(move)
        }
        return goalMove(moveID)?.status ?? move.status
    }

    /// `<data>/moves/<moveID>`: the package, and a target's notes and replaced stubs.
    func moveFolder(_ moveID: String) -> URL { directory.appendingPathComponent("moves").appendingPathComponent(moveID) }
    func readManifest(_ moveID: String) throws -> GoalMoveManifest {
        let data = try Data(contentsOf: moveFolder(moveID).appendingPathComponent("package/manifest.json"))
        return try JSONDecoder().decode(GoalMoveManifest.self, from: data)
    }
}
