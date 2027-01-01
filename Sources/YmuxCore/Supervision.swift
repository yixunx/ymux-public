import Foundation

public struct SupervisorUpdate: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var sourceID: String
    public var managerID: String
    public var kind: String
    public var detail: String
    public var goalID: String?
    /// The discussion entry recording this user feedback (#149).
    public var ledgerEntryID: String?
    public var isHumanFeedback: Bool { sourceID == "human" && goalID != nil && ["Human action reply", "Human action completed", "Goal message"].contains(kind) }
    /// A guided-review comment, reply or update request from the user (#188).
    public var isReviewFeedback: Bool { sourceID == "human" && goalID != nil && kind.hasPrefix("Review ") }
    /// Written by the user rather than an agent.
    public var isUserOrigin: Bool { isHumanFeedback || isReviewFeedback }
    public var delivery = "pending"
    /// Retired front-manager mail is kept for audit, outside the actionable inbox (#349).
    public var retiredAt: Date?
    public var retirementReason: String?
    /// Sender provenance, separate from goal-addressed feedback (which follows lead replacement).
    public var sourceGoalID: String?
    /// A message one goal's lead sent another goal (#441): addressed to that goal (`goalID`), so it
    /// follows its lead's replacement, and from the sender's goal (`sourceGoalID`). Agent evidence.
    public var isCrossGoal: Bool { kind == "Message" && goalID != nil && sourceGoalID != nil && goalID != sourceGoalID }
    /// The guided-review comment or reply this message delivers; its block is
    /// written for the reader when delivered, so a reply carries only what the
    /// reader's conversation hasn't seen. Nil for update requests and older messages.
    public var review: ReviewFeedbackRef?
    /// The guide targeted by requests that address the whole review.
    var reviewGuideID: String?
    /// The goal event queued with this review feedback, when the goal has a lead.
    var reviewEventID: String?
    /// When the goal manager read it with ymux_read_inbox (#393): it then starts no turn of its own,
    /// acknowledged or not. `delivery` stays as it was, since that's what the reader is shown.
    public var readAt: Date?
    public var createdAt = Date()
    /// How many sends with an unknown outcome carried it (#406).
    public var uncertainSends: Int?
}

public struct ReviewFeedbackRef: Codable, Equatable {
    public var guideID: String
    public var commentID: String
    /// Nil for the comment itself.
    public var replyID: String?
    /// Where the comment's lines are, from the checkout when it was sent
    /// (`Coordinator.reviewLocation`).
    public var location: String
}

public enum Hierarchy {
    public static func isDescendant(_ id: String, of ancestor: String, sessions: [Session]) -> Bool {
        isDescendant(id, of: ancestor, parents: parents(sessions))
    }
    /// Each session's manager (`parentID`), by session ID; the first session, should an ID repeat.
    /// Build it once to ask `isDescendant` about many sessions (#485).
    public static func parents(_ sessions: [Session]) -> [String: String?] {
        var parents: [String: String?] = [:]
        parents.reserveCapacity(sessions.count)
        for s in sessions where parents[s.id] == nil { parents[s.id] = .some(s.parentID) }
        return parents
    }
    public static func isDescendant(_ id: String, of ancestor: String, parents: [String: String?]) -> Bool {
        var cursor = parents[id] ?? nil
        var seen: Set<String> = [id]
        while let current = cursor, seen.insert(current).inserted {
            if current == ancestor { return true }
            cursor = parents[current] ?? nil
        }
        return false
    }
    public static func validateParent(childID: String?, parentID: String, sessions: [Session]) throws {
        guard let parent = sessions.first(where: { $0.id == parentID }), parent.manager, !parent.archived else {
            throw YmuxError.message("Choose an active manager")
        }
        if let childID, childID == parentID || isDescendant(parentID, of: childID, sessions: sessions) {
            throw YmuxError.message("A reporting relationship cannot form a cycle")
        }
    }
}

@MainActor extension Coordinator {
    public var topManager: Session? { view.topManager }
    public var pendingUpdateCount: Int { (state.supervisorUpdates ?? []).filter { update in update.delivery == "pending" && view.inboxUpdateIsActionable(update) && state.sessions.contains { $0.id == update.managerID && !$0.archived } }.count }
    public func reviewWorkers(_ id: String) async throws {
        try await send(id, text: "Read your ymux inbox, acknowledge the messages you receive, and inspect current team progress and worker evidence. Reconcile any uncertain previous delivery against this conversation. Summarize results and decisions, and follow up only on work already authorized by the user.")
        try persist("supervision.manual_review")
    }
    func adoptUnassignedSessions() {
        guard let manager = topManager else { return }
        for i in state.sessions.indices where !state.sessions[i].manager && !state.sessions[i].isStandalone && !state.sessions[i].archived && state.sessions[i].parentID == nil {
            state.sessions[i].parentID = manager.id
        }
    }
    public func assignManager(_ id: String, parentID: String, expectedRevision: Int) throws {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }), !state.sessions[i].archived, !state.sessions[i].isStandalone,
              state.sessions[i].revision == expectedRevision else { throw YmuxError.message("Inspect the session's current revision before assigning it") }
        try Hierarchy.validateParent(childID: id, parentID: parentID, sessions: state.sessions)
        // Keep the top-level user conversation in place.
        guard !state.sessions[i].isGoalManager else { throw YmuxError.message("The top manager remains the root; assign its reports instead") }
        if let goalID = state.sessions[i].goalID, state.sessions[i].parentID != parentID {
            queueGoalReview(goalID, reason: "A report moved to another manager")
            state.sessions[i].goalID = nil; state.sessions[i].goalArchiveRevision = nil
        }
        state.sessions[i].parentID = parentID; state.sessions[i].revision += 1
        for j in (state.supervisorUpdates ?? []).indices where state.supervisorUpdates?[j].sourceID == id && state.supervisorUpdates?[j].delivery == "pending" && state.supervisorUpdates?[j].kind != "Message" {
            state.supervisorUpdates?[j].managerID = parentID
        }
        enqueueUpdate(from: id, kind: "Report assigned", detail: "Inspect this session's current intent and progress before coordinating it.")
        try persist("hierarchy.assigned")
    }
    public func retireWorker(_ id: String, expectedRevision: Int) throws {
        guard let s = state.sessions.first(where: { $0.id == id }), !s.manager, !s.isStandalone, !s.archived else { throw YmuxError.message("Choose an active worker") }
        // A worker ymux stopped restoring can't be confirmed idle; it can still be retired (#445).
        try ControlPolicy.validate(session: s, expectedRevision: expectedRevision, caller: "manager", unconfirmable: restoreStopped(id))
        guard !inFlight.contains(id), !isHeldUp(id), !externalTerminalIsOpen(id), s.terminalPID == nil else {
            throw YmuxError.message("Settle pending actions, human input, and external terminals before retiring this worker")
        }
        terminals?.stop(id)
        try archive(id)
    }
    nonisolated static let replyLimit = 24000
    /// A finished reply as a session keeps it and leads read it (#186). A long
    /// reply keeps its beginning, where workers state the task and first
    /// findings, and its end, with a note saying how much was cut between them.
    nonisolated static func clippedReply(_ text: String) -> String {
        let count = text.count
        guard count > replyLimit else { return text }
        let half = (replyLimit - 100) / 2
        return String(text.prefix(half)) + "\n\n[… ymux omitted \(count - 2 * half) characters of this reply here …]\n\n" + String(text.suffix(half))
    }
    static let codexRefusalMessage = "Codex blocked this turn under its safety policy."
    static func isCodexPolicyRefusal(_ turn: Object) -> Bool {
        let info = string(object(turn["error"])["codexErrorInfo"])
        return ["cyberPolicy", "bioPolicy", "misalignmentPolicyViolation"].contains(info)
    }
    static func turnOutcome(_ turn: Object) -> String {
        let status = string(turn["status"])
        if isCodexPolicyRefusal(turn) { return status + ": " + codexRefusalMessage }
        if let error = turn["error"], !(error is NSNull) { return status + ": " + jsonText(error) }
        return status
    }
    static func turnOutput(_ turn: Object) -> String {
        if isCodexPolicyRefusal(turn) { return codexRefusalMessage }
        return (turn["items"] as? [Object] ?? []).filter { string($0["type"]) == "agentMessage" }.map { string($0["text"]) }.joined(separator: "\n\n")
    }
    func recordCompletion(sessionID: String, turn: Object) {
        guard let i = state.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let turnID = string(turn["id"])
        guard !turnID.isEmpty, state.sessions[i].reportedTurnID != turnID else { return }
        // A restored thread can be the first time we see the final answer.
        recordDiscussionReply(sessionID, turn: turn)
        // A restore can be the first time we learn that a long turn ended. Start the idle
        // period here too, but never restart it for another read of the same turn (#531).
        state.sessions[i].updatedAt = Date()
        state.sessions[i].reportedTurnID = turnID; state.sessions[i].reportedTurnStatus = string(turn["status"])
        state.sessions[i].lastOutcome = Self.turnOutcome(turn)
        let output = Self.turnOutput(turn)
        if !output.isEmpty { state.sessions[i].latestOutput = Self.clippedReply(output) }
        recordGoalCheckTurn(sessionID: sessionID, turnID: turnID, status: string(turn["status"]), outcome: state.sessions[i].lastOutcome)
        recordCoordinatorResult(sessionID: sessionID, turnID: turnID, status: string(turn["status"]), output: state.sessions[i].latestOutput)
        recordGoalEvidence(sessionID: sessionID, turnID: turnID)
        goalEvent(sessionID: sessionID, reason: "Associated session stopped; read its final reply to see whether it finished or is waiting for something")
        // A turn's end only says the session stopped. What that means is in its final
        // reply, which the manager reads; ymux adds only what it knows for certain.
        var report = state.sessions[i].latestOutput
        if let tasks = claudeBackgroundTasks[sessionID], !tasks.isEmpty {
            report += "\n\n[ymux: this session still has \(tasks.count) background task(s) running. \(state.sessions[i].provider.title) starts a new turn when one finishes, and ymux reports again when that turn ends.]"
        }
        if let denied = deniedCallReport(state.sessions[i], turnID: turnID) { report += "\n\n" + denied }
        let outcome = state.sessions[i].lastOutcome
        enqueueUpdate(from: sessionID, kind: outcome == "completed" ? "Turn ended" : "Turn " + outcome, detail: report)
    }
    func enqueueUpdate(from id: String, kind: String, detail: String) {
        guard let s = state.sessions.first(where: { $0.id == id }), !s.archived, !s.isStandalone,
              let parent = s.parentID, state.sessions.contains(where: { $0.id == parent && $0.manager && !$0.archived }) else { return }
        let requests = ["Needs human input", Self.askedUpdate]
        if requests.contains(kind) { goalEvent(sessionID: id, reason: "An associated session needs human input") }
        // An automatic lead reports through its goal (discussion, latest output,
        // notifications). Its parent is the front conversation, which has no standing
        // wait, so these reports only piled up there (#153).
        if isAutomaticLead(s) { return }
        var updates = state.supervisorUpdates ?? []
        // Coalesce pending evidence for one source, retaining attention separately.
        updates.removeAll { $0.sourceID == id && $0.managerID == parent && $0.delivery == "pending" && $0.kind != "Message" && ($0.kind == kind || !requests.contains($0.kind) && !requests.contains(kind)) }
        updates.append(SupervisorUpdate(sourceID: id, managerID: parent, kind: kind, detail: Self.clippedReply(detail)))
        state.supervisorUpdates = updates
        wakeInbox(parent)
    }
    func isAutomaticLead(_ session: Session) -> Bool {
        guard let goalID = session.coordinatorGoalID else { return false }
        return state.goals?.contains { $0.id == goalID && $0.automaticOwner == true } == true
    }
    /// Removes inbox records nobody will read (#153): anything addressed to an
    /// archived or deleted session, and lifecycle reports from an archived session
    /// or an automatic lead. The reported output stays on the session and goal.
    /// Goal-addressed feedback is kept. Explicit mail to the front manager from
    /// closed goals or retired senders is retained with a retirement reason (#349);
    /// messages to other live recipients retain the #153 behavior.
    @discardableResult func pruneUnreadableInbox() -> Bool {
        guard let updates = state.supervisorUpdates else { return false }
        let sessions = Dictionary(state.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let workspace = view
        var retired = false
        let retained = updates.map { update -> SupervisorUpdate in
            guard update.retiredAt == nil, let reason = workspace.managerInboxRetirementReason(update) else { return update }
            var update = update; update.retiredAt = Date(); update.retirementReason = reason
            retired = true
            return update
        }
        let kept = retained.filter { update in
            guard let recipient = sessions[update.managerID], !recipient.archived else { return update.isUserOrigin }
            guard update.kind != "Message", update.goalID == nil, update.sourceID != "human" else { return true }
            guard let source = sessions[update.sourceID] else { return false }
            // The conversation that asked has been replaced.
            if update.kind == Self.askedUpdate, update.delivery == "pending", !source.hasOpenAskedQuestions { return false }
            return !source.archived && !isAutomaticLead(source)
        }
        guard retired || kept.count != updates.count else { return false }
        state.supervisorUpdates = kept
        return true
    }
    public func startMaintenance() {
        guard maintenanceTask == nil else { return }
        maintenanceEnabled = true
        recoverUncertainDeliveries()
        saveUI()
        Task { await recordReviewRepositories() }
        removeUnusedConnectionFolders()
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.maintenanceTick()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { break }
            }
        }
        // Watches and triggers poll on their own loop: nothing a maintenance tick waits on holds them up (#444).
        startWatchLoop()
    }
    public func stopMaintenance() {
        maintenanceEnabled = false; maintenanceTask?.cancel(); maintenanceTask = nil
        stopWatchLoop(); maintenanceProgress = MaintenanceProgress()
        for task in goalWorkTasks.values { task.cancel() }; goalWorkTasks.removeAll()
        goalWorkNeedsPass.removeAll()
        cancelHibernation()
        cancelInboxWaits(reason: "App maintenance stopped")
    }
    /// Loads Claude's models and restores its sessions once, when Codex isn't there to do it.
    func startClaudeWithoutCodex() async {
        guard !claudeStartedWithoutCodex else { return }
        claudeStartedWithoutCodex = true
        await refreshModelCatalog()
        let restorable = state.sessions.filter { $0.provider != .codex && canStartWork(provider: $0.provider) && shouldRestoreAutomatically($0) }
        let pending = Self.restoreOrder(restorable, goals: state.goals ?? [], selectedID: prioritizedSessionIDs.first)
        guard !pending.isEmpty else { return }
        restoringSessionIDs.formUnion(pending)
        var remaining = pending[...]
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<max(1, min(restoreConcurrency, pending.count)) {
                group.addTask { @MainActor in
                    while let id = remaining.popFirst() {
                        defer { self.restoringSessionIDs.remove(id) }
                        guard let p = self.view.session(id)?.provider, p != .codex else { continue }
                        do { try await self.restoreIfNeeded(id) } catch { self.errorMessage = "Session recovery: \(error.localizedDescription)" }
                    }
                }
            }
        }
    }
    /// One pass of maintenance. Its steps run one after another and several wait (a connect
    /// restores every saved session before it returns), so a tick can take long; the watch loop
    /// notes one that waits more than a minute in `maintenance.log`, with the step (#444).
    func maintenanceTick() async {
        beginMaintenanceTick()
        defer { finishMaintenanceTick() }
        await maintenanceSteps()
    }
    private func maintenanceSteps() async {
        guard maintenanceEnabled, !isConnecting else { return }
        notePower()
        if state.settings.showUsageLimits == true { pollUsageLimits() }
        if Date() >= nextCatalogRefresh, !discoveringProjects, !state.settings.projectRoot.isEmpty {
            Task { await discoverProjectsAsync() }
        }
        cleanupReplacedQuickChats()
        parkSettledTerminals()
        if pruneUnreadableInbox() { try? persist("inbox.pruned") }
        // Creating a goal needs no connection; its lead starts when one is available.
        runDueScheduledGoals()
        let draining = hostDraining && host.isRunning
        if draining {
            if Date().timeIntervalSince(lastDrainCheck) >= 4 {
                maintenanceStep("read what Codex’s restart drain waits for")
                await checkDrain()
            }
            // Claude agents work on meanwhile, so a lead hears at once of a Codex worker
            // whose turn the drain check found ended (#462). `connect` stopped short of them.
            maintenanceStep("restore Claude sessions while Codex drains")
            await startClaudeWithoutCodex()
            guard !isConnecting else { return }
        } else if hostDraining {
            maintenanceStep("connect after Codex drained")
            do { try await connect() } catch { connectionDetail = "Waiting to reconnect: " + error.localizedDescription }
            return
        }
        do { try reconcileGoals() } catch { errorMessage = "Goal reconciliation: " + error.localizedDescription }
        // Pull request and issue watches and script triggers poll from `watchTick`, on their own loop (#444).
        if !client.connected, !draining {
            if Date() >= nextReconnect {
                maintenanceStep("connect (starts Codex and restores saved sessions)")
                do {
                    try await connect()
                    if client.connected || hostDraining { return }
                    // It connected, then lost the connection while restoring sessions: that is
                    // a failed attempt too, and the next one waits longer (#445).
                    throw YmuxError.message(lostWhileRestoringDescription())
                } catch {
                    reconnectAttempt += 1
                    let delay = min(30.0, pow(2, Double(min(5, reconnectAttempt))))
                    nextReconnect = Date().addingTimeInterval(delay)
                    connectionDetail = "Retrying in \(Int(delay))s: \(error.localizedDescription)"
                }
            }
            // Claude agents keep working without Codex; each step below checks its agent's provider.
            maintenanceStep("restore Claude sessions without Codex")
            await startClaudeWithoutCodex()
            guard !isConnecting else { return }
        }
        maintenanceStep("reconcile goal owners")
        await reconcileGoalOwners()
        maintenanceStep("deliver goal reviews")
        do { try await deliverGoalReviews() } catch { errorMessage = "Goal review needs attention: " + error.localizedDescription }
        releaseWaitsForGoalEvents()
        for session in state.sessions where !session.archived && session.pendingClaudeInput != nil {
            await deliverClaudeInput(session.id)
        }
        maintenanceStep("deliver idle mail")
        await deliverIdleMail()
        maintenanceStep("")
        // A fresh lead's handover is a turn too: not in a maintenance wake (#412).
        if systemFullyAwake?() != false { startFreshLeadsWhenIdle() }
        hibernationTick()
        watchdogTick()
        // Lifecycle notifications are primary; reconcile every 30s for missed events,
        // terminal-only activity, and completed work while disconnected.
        if Date().timeIntervalSince(lastReconciliation) >= 30 {
            lastReconciliation = Date()
            var reconciliationFailed = false
            // A settled agent of a finished goal stays stopped (#210): refreshing it
            // would start its Claude process or load its Codex thread.
            // So does a hibernated one (#390).
            // Nor one ymux stopped restoring (#445): Refresh status tries it again.
            for id in state.sessions.filter({ $0.activity != "Idle" || $0.activeTurn != nil }).map(\.id) {
                guard maintenanceEnabled else { return }
                guard !inFlight.contains(id), let session = view.session(id), shouldRestoreAutomatically(session), !restoreStopped(id) else { continue }
                maintenanceStep("reconcile session \(id.prefix(8))")
                do {
                    if session.provider != .codex { _ = try await refresh(id); continue }
                    // A draining Codex can't resume a thread; `checkDrain` reads those.
                    guard client.connected, !hostDraining else { continue }
                    // One whose restore failed isn't loaded, so Codex can't read it (#445):
                    // try the restore again, which counts, so it's set aside by name.
                    if restoreFailures[id] != nil { try await refresh(id); persistInBackground("supervision.reconciled"); continue }
                    let response = try await client.call("thread/read", ["threadId": session.threadID, "includeTurns": false])
                    // A human may start/steer while the read is in flight; stale
                    // reads must not overwrite its live state.
                    guard let current = view.session(id), shouldRestoreAutomatically(current), current.threadID == session.threadID,
                          current.revision == session.revision, current.updatedAt == session.updatedAt else { continue }
                    let thread = object(response["thread"])
                    let status = string(object(thread["status"])["type"])
                    if status != "active" || current.activeTurn == nil {
                        // This Codex version cannot list turns via thread/read.
                        // Resume supplies history when an event was missed.
                        try await refresh(id)
                    } else { reconcileObservedThread(thread, sessionID: id) }
                    persistInBackground("supervision.reconciled")
                }
                catch {
                    guard let current = view.session(id), shouldRestoreAutomatically(current), current.provider == session.provider else { continue }
                    reconciliationFailed = true
                    connectionDetail = stoppedRestoresDescription() ?? "Session reconciliation (\(sessionName(id))): \(error.localizedDescription)"
                }
            }
            if !reconciliationFailed, connectionDetail.hasPrefix("Session reconciliation") { connectionDetail = stoppedRestoresDescription() ?? "" }
        }
    }
}

extension WorkspaceView {
    /// A body that reads it redraws when the goal manager's session changes, not when any does.
    /// The default for legacy and targetless calls is always the oldest open root.
    public var topManager: Session? { derived("topManager") { $0.state.sessions.first(where: \.isGoalManager) } }
}
