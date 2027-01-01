import Foundation
import YmuxProtocol

/// Why a background goal left Background (#295). A background goal stays in Background while
/// it works; it comes out when it needs the user or has one of these problems, and goes back
/// once they're resolved. Each problem has a key that names its occurrence (the failed turn,
/// the error text, the open run a schedule skipped), so the goal's
/// discussion and the user hear of each one once (`reconcileBackgroundGoals`).
public struct BackgroundProblem: Codable, Equatable, Sendable {
    /// `agentStopped`, `ownerSetup` or `runSkipped` (`delivery_unknown` before #406); a string so
    /// data from another ymux with other kinds still loads.
    public var kind: String
    public var key: String
    /// What the goal page and the notification say.
    public var reason: String
    /// When ymux first saw it.
    public var since: Date
    public init(kind: String, key: String, reason: String, since: Date) { self.kind = kind; self.key = key; self.reason = reason; self.since = since }

    /// Delivery ambiguities and lead setup failures still require their recovery controls.
    public var canDismiss: Bool { kind == Self.agentStopped || kind == Self.runSkipped }

    /// A visible check retry or skipped-run warning updates until dismissed or resolved.
    var notificationGroup: String? {
        let parts = key.split(separator: ":")
        if kind == Self.runSkipped { return parts.prefix(3).joined(separator: ":") }
        if kind == Self.agentStopped, key.hasPrefix("check-retry:") { return parts.prefix(2).joined(separator: ":") }
        return nil
    }

    public static let agentStopped = "agent_stopped", ownerSetup = "owner_setup", runSkipped = "run_skipped"
    /// The discussion entry that records a new problem: by ymux, and it notifies (`GoalNotification`).
    public static let entryKind = "alert"
}

extension WorkspaceView {
    /// The problems of an open top-level background goal's family now (#295), in the order the
    /// goal page lists them; empty for any other goal. Each holds until what it names changes:
    /// - `ownerSetup`: an open family goal's lead couldn't be created (`ownerSetupError`), or its
    ///   Claude lead couldn't start (`claudeStartProblems`).
    /// - `agentStopped`: an unresolved scheduled check failure, including during its retries.
    ///   Hide it while the lead runs an unrelated turn, or if the user dismissed that occurrence.
    ///   Otherwise, while nothing in the family is busy (`goalIsBusy`: no agent in a turn
    ///   or with background tasks, no update or message waiting for one), a lead whose last turn
    ///   failed or was interrupted, or such a worker when no lead would hear of it (no lead on
    ///   its goal or the goals above it). A busy family is still moving: a pending update starts
    ///   the lead's next turn, and a worker's report reaches its lead, which handles it.
    ///   A lead interrupted while its goal waits for something isn't one (`stillWaits`, #384).
    /// - `runSkipped`: the goal's schedule skipped a run because this run is still open
    ///   (`ScheduledGoal.skippedRunAt`, kept until a run starts).
    public func backgroundProblems(_ root: Goal) -> [(kind: String, key: String, reason: String)] {
        backgroundProblems(root, busy: goalIsBusy(root))
    }
    /// The same, with `busy` (`goalIsBusy`) already known, as the sidebar's summary has it.
    func backgroundProblems(_ root: Goal, busy: Bool, now: Date = Date()) -> [(kind: String, key: String, reason: String)] {
        guard root.parentGoalID == nil, root.background == true, root.status == "active" else { return [] }
        let family = goalFamily(root).filter { $0.status != "done" }
        var problems: [(kind: String, key: String, reason: String)] = []
        for goal in family {
            if let error = goal.ownerSetupError { problems.append((BackgroundProblem.ownerSetup, "setup:\(goal.id):\(error)", "The lead agent couldn't start: " + error)) }
            if let owner = goalOwner(goal), let problem = claudeStartProblems[owner.id] { problems.append((BackgroundProblem.ownerSetup, "start:\(owner.id):\(problem)", problem)) }
            if let key = goal.checkRetryFailureKey, let note = visibleCheckRetryFailure(goal, now: now) {
                problems.append((BackgroundProblem.agentStopped, key, note))
            }
        }
        if !busy {
            func stop(_ session: Session) -> Bool? {
                guard !session.archived, !session.isHistoryOnly, session.activeTurn == nil,
                      !waitingSessionIDs.contains(session.id), !hasBackgroundWork(session) else { return nil }
                return stoppedWithFailure(session)
            }
            let goalsByID = Dictionary(family.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            /// The lead that hears of the goal's workers: its own, or the nearest one above it.
            func handler(_ goal: Goal) -> Session? {
                var current: Goal? = goal, seen = Set<String>()
                while let g = current, seen.insert(g.id).inserted {
                    if let owner = goalOwner(g) { return owner }
                    current = g.parentGoalID.flatMap { goalsByID[$0] }
                }
                return nil
            }
            var leads = Set<String>()
            for goal in family {
                guard let lead = goalOwner(goal), leads.insert(lead.id).inserted, let stopped = stop(lead),
                      stopped || !stillWaits(goal, lead: lead, now: now),
                      visibleCheckRetryFailure(goal) == nil, !checkFailureMatchesLastTurn(goal, lead: lead) else { continue }
                let what = stopped ? "The lead agent's last turn failed" + Self.failureMessage(lead.lastOutcome) : "The lead agent was interrupted"
                problems.append((BackgroundProblem.agentStopped, stoppedProblemKey(lead), what + ", and no agent is working on the goal."))
            }
            for goal in family where handler(goal) == nil {
                for worker in goalWorkers(goal.id) where !leads.contains(worker.id) {
                    guard let stopped = stop(worker) else { continue }
                    let what = "\(worker.title) " + (stopped ? "stopped with an error" + Self.failureMessage(worker.lastOutcome) : "was interrupted")
                    problems.append((BackgroundProblem.agentStopped, stoppedProblemKey(worker), what + ", and the goal has no lead to handle it."))
                }
            }
        }
        for item in state.scheduledGoals ?? [] where item.lastGoalID == root.id {
            guard let at = item.skippedRunAt, at.isHostDate else { continue }
            let runs = item.skippedRuns ?? 1, name = item.title.replacingOccurrences(of: ScheduledGoal.timestampToken, with: "…").trimmingCharacters(in: .whitespaces)
            let skipped = runs == 1 ? "a run" : "\(runs) runs, the latest"
            problems.append((BackgroundProblem.runSkipped, skippedProblemKey(item, rootID: root.id),
                             "Its schedule\(name.isEmpty ? "" : " “\(name)”") skipped \(skipped) at \(GoalRepeat.format(at, .dateTime)), because this run is still open. Close it so the next run can start."))
        }
        let dismissed = Set(root.dismissedBackgroundProblemKeys ?? [])
        return problems.filter { !dismissed.contains($0.key) }
    }

    /// The last reported outcome may still matter while a new turn is running.
    func stoppedWithFailure(_ session: Session) -> Bool? {
        if session.lastOutcome.hasPrefix("failed") || session.reportedTurnStatus == "failed" { return true }
        if session.lastOutcome == "interrupted" || session.reportedTurnStatus == "interrupted" { return false }
        return nil
    }

    func stoppedProblemKey(_ session: Session) -> String {
        "stopped:\(session.id):" + (session.reportedTurnID ?? session.lastOutcome)
    }

    private func skippedProblemKey(_ item: ScheduledGoal, rootID: String) -> String {
        "skipped:\(item.id):\(rootID):\(item.skippedRuns ?? 1)"
    }

    func isBackgroundProblemDismissed(_ key: String, on goal: Goal) -> Bool {
        let root = goal.parentGoalID == nil ? goal : goalHierarchyIndex.byID[goalRootID(goal.id)]
        return root?.dismissedBackgroundProblemKeys?.contains(key) == true
    }

    /// Retain a dismissal through unrelated work, snoozing and relaunch. A problem's replacement
    /// or resolution retires the key, so there is only one entry per outstanding occurrence.
    func retainedBackgroundProblemKeys(_ root: Goal) -> Set<String> {
        guard root.parentGoalID == nil else { return [] }
        let family = goalFamily(root)
        let checks = family.compactMap(\.checkRetryFailureKey)
        let stops = family.flatMap { goalAssociatedSessions($0) }.filter { stoppedWithFailure($0) != nil }.map(stoppedProblemKey)
        let skips = (state.scheduledGoals ?? []).filter { $0.lastGoalID == root.id && $0.skippedRunAt != nil }.map { skippedProblemKey($0, rootID: root.id) }
        return Set(checks + stops + skips)
    }

    /// The failed check ask's warning, while it describes the lead's state now (#412): once the lead
    /// is given a turn again, or runs one, the warning goes, also for the check's own retry; if that
    /// turn fails, its failure is the new warning. It says when ymux asks again.
    func visibleCheckRetryFailure(_ goal: Goal, now: Date = Date()) -> String? {
        guard let failure = goal.checkRetryFailure, let key = goal.checkRetryFailureKey,
              !isBackgroundProblemDismissed(key, on: goal) else { return nil }
        if let lead = goalOwner(goal) {
            if lead.activeTurn != nil || goal.reviewState == "sending" || claudeStartingTurns.contains(lead.id) { return nil }
            if (lead.reportedTurnStatus == "failed" || lead.lastOutcome.hasPrefix("failed")),
               !checkFailureMatchesLastTurn(goal, lead: lead) { return nil }
        }
        return "The lead agent's last turn failed" + Self.failureMessage(failure) + "." + checkRetryTime(goal, now: now)
    }

    /// " ymux asks again at 09:33, or when the Mac fully wakes." for a failed check ask (#412), or ""
    /// when ymux won't ask by itself (the goal is the lead's own to work on, or its agents are busy).
    func checkRetryTime(_ goal: Goal, now: Date = Date()) -> String {
        guard goal.automaticOwner != true || dueCheckBlockers(goal).isEmpty,
              let next = goal.checks.filter({ $0.nextCheck <= now && $0.pendingAsk == nil && $0.lastAskFailureAt != nil && willAskAgain($0, goal: goal) })
                .compactMap(\.nextAskAt).min() else { return "" }
        guard next.isHostDate else { return "" }
        if next > now { return " ymux asks again at \(GoalRepeat.format(next, .clock)), or when the Mac fully wakes." }
        return " ymux asks again once the Mac is fully awake."
    }

    /// Keep a single warning for the check failure, even when its check warning was dismissed.
    func checkFailureMatchesLastTurn(_ goal: Goal, lead: Session) -> Bool {
        // Older saves only have the outcome, which came from the same session's completion.
        if let occurrence = goal.checkRetryFailureOccurrence, !occurrence.turnID.isEmpty {
            return occurrence.matches(leadID: lead.id, turnID: lead.reportedTurnID)
        }
        return (goal.checkRetryFailureOccurrence == nil || lead.reportedTurnID == nil) && goal.checkRetryFailure == lead.lastOutcome
    }

    /// Whether a goal whose lead was interrupted waits for something that starts the lead's next
    /// turn, so it needs no agent meanwhile (#384): an external wait whose every check is in the
    /// future or watched by ymux, or a human wait with an open action. #60 doesn't continue these.
    ///
    /// A due check ymux hasn't asked about is one it asks about within seconds (`reconcileGoals`),
    /// so it counts as a wait: at launch or after sleep it's often seen first. Once asked, it's due.
    ///
    /// The wait may be what an earlier turn recorded. If the interrupted turn was handling
    /// something ymux sent the lead (a user's message, a watch's event, a worker's report) and
    /// hadn't updated the goal, nothing would handle that now, so the goal doesn't just wait.
    func stillWaits(_ goal: Goal, lead: Session, now: Date) -> Bool {
        switch goalWorkState(goal) {
        case .agent: return false
        case .external: guard !goal.checks.isEmpty, goal.checks.allSatisfy({ $0.nextCheck > now || $0.isWatched || ($0.requestedAt == nil && goal.status == "active") }) else { return false }
        case .human: guard !goal.humanActions.isEmpty else { return false }
        }
        // Feedback the lead received and hasn't acknowledged.
        if (state.supervisorUpdates ?? []).contains(where: { $0.managerID == lead.id && $0.goalID == goal.id && $0.retiredAt == nil }) { return false }
        guard let turn = lead.reportedTurnID, goal.leadUpdateTurnID != turn else { return true }
        return !(goal.reviewEvents ?? []).contains { $0.turnID == turn }
    }

    /// ": <message>" from a failed turn's outcome ("failed: {json}" or "failed: text"), or "".
    nonisolated static func failureMessage(_ outcome: String) -> String {
        guard outcome.hasPrefix("failed") else { return "" }
        let detail = outcome.dropFirst("failed".count).drop { $0 == ":" || $0 == " " }
        let body = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any]
        let message = (body?["message"] as? String ?? String(detail)).trimmingCharacters(in: CharacterSet(charactersIn: ". \n"))
        // Room for a Claude API error's summary, which keeps its error name and model (#503).
        return message.isEmpty ? "" : ": " + String(message.prefix(420))
    }
}

extension GoalCheck {
    /// ymux polls a watch for this check, and its polls work: a change wakes the lead.
    var isWatched: Bool { polledWatch.map { $0.watch.failures < LineWatch.failureLimit } ?? false }
}

@MainActor extension Coordinator {
    package func reportInvalidBackgroundDates(_ log: (String) -> Void) {
        // Only IDs, never the check text or a provider's error. These records
        // remain on disk; projection omits their unusable times (#543).
        for goal in state.goals ?? [] {
            for check in goal.checks where check.lastAskFailureAt.map({ !$0.isHostDate }) == true {
                log("ignoring invalid retry time for goal \(goal.id), check \(check.id)")
            }
        }
        for item in state.scheduledGoals ?? [] where item.skippedRunAt.map({ !$0.isHostDate }) == true {
            log("ignoring invalid skipped-run time for schedule \(item.id)")
        }
    }

    /// Runs `reconcileBackgroundGoals` once after the current change (#295); every published
    /// change asks for it, and repeated asks before it runs are one.
    func queueBackgroundReconcile() {
        guard !backgroundReconcileQueued else { return }
        backgroundReconcileQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backgroundReconcileQueued = false
                self.reconcileBackgroundGoalsWithProjection()
            }
        }
    }

    /// Runs `reconcileBackgroundGoals` for a change, with the sidebar's projection it reads. While
    /// the user types, that projection waits for a pause in typing, or at most `ViewRefresh.maxDelay`
    /// (#121); reconciling at once would rebuild it after every agent's change and undo that wait
    /// (#485). So the reconcile waits with it, and runs right after its next rebuild.
    func reconcileBackgroundGoalsWithProjection() {
        guard hasBackgroundGoalState else { backgroundReconcileWaits = false; return }
        guard projection.isStale, viewRefresh.typing else { backgroundReconcileWaits = false; reconcileBackgroundGoals(); return }
        if !backgroundReconcileFollowsProjection {
            backgroundReconcileFollowsProjection = true
            projection.addRebuildHandler { [weak self] in
                guard let self, self.backgroundReconcileWaits else { return }
                self.backgroundReconcileWaits = false
                self.reconcileBackgroundGoals()
            }
        }
        backgroundReconcileWaits = true
        // As the run-loop observer would: rebuilds now if it has waited long enough, else checks again at a pause.
        projection.applyIfStale(deferringWhileTyping: true)
    }

    /// Whether any goal is in Background or has its problems stored: otherwise there's nothing to reconcile.
    var hasBackgroundGoalState: Bool {
        (state.goals ?? []).contains { $0.background == true || $0.backgroundProblems != nil || $0.dismissedBackgroundProblemKeys != nil }
    }

    public var canDismissBackgroundProblems: Bool { true }

    /// Dismisses one problem on the host that owns it. Repeating a stale or already
    /// applied command is harmless, and its key cannot apply to a different failure.
    @discardableResult public func dismissBackgroundProblem(_ rootID: String, key: String) throws -> Bool {
        guard let root = state.goals?.first(where: { $0.id == rootID }) else { throw YmuxError.message("Choose a background goal") }
        guard root.parentGoalID == nil, root.background == true, root.status == "active",
              let problem = root.backgroundProblems?.first(where: { $0.key == key }) else { return false }
        guard problem.canDismiss else { throw YmuxError.message("This problem requires attention and cannot be dismissed") }
        guard root.dismissedBackgroundProblemKeys?.contains(key) != true,
              view.retainedBackgroundProblemKeys(root).contains(key) else { return false }
        try ensureGoalNotMoving(rootID)
        return try reconcileBackgroundGoals(now: Date(), dismissal: (rootID, key))
    }

    /// Brings each top-level background goal's stored problems (`Goal.backgroundProblems`) up to
    /// date with `WorkspaceView.backgroundProblems` (#295), and records whether it surfaced.
    /// A problem whose key wasn't stored yet is new: ymux adds a discussion entry saying why the
    /// goal left Background, marks the goal unread unless the user is looking at it, saves, and
    /// then tells the post listeners (the app's notification). The key is saved with the goal,
    /// so recomputing, relaunching or another problem on the same goal never repeats it; a new
    /// occurrence (another failed turn) has a new key. When the last
    /// problem goes, an entry says the goal went back to Background. Returns whether it changed anything.
    @discardableResult public func reconcileBackgroundGoals(now: Date = Date()) -> Bool {
        let began = ProcessInfo.processInfo.systemUptime
        defer { perfCounters.record("reconcileBackgroundGoals", since: began) }
        do { return try reconcileBackgroundGoals(now: now, dismissal: nil) }
        catch { errorMessage = "Background goals: " + error.localizedDescription; return false }
    }

    /// Save the dismissal, presentation, and history together so they agree after relaunch.
    private func reconcileBackgroundGoals(now: Date, dismissal: (rootID: String, key: String)?) throws -> Bool {
        guard hasBackgroundGoalState, let goals = state.goals else { return false }
        let view = self.view
        // Each goal's phase and busy signal, as the sidebar computed them for this change (one
        // pass over each family), rather than computing them again here.
        projection.applyIfStale()
        let summaries = projection.goals
        let checkSources = Dictionary(goals.enumerated().compactMap { index, goal in goal.checkRetryFailureKey.map { ($0, index) } },
                                      uniquingKeysWith: { first, _ in first })
        var updated = goals, alerts: [(goalID: String, entry: GoalLedgerEntry)] = []
        // Whether `updated` differs from `goals`: comparing every goal again at the end costs more.
        var changed = false
        for (i, goal) in goals.enumerated() where goal.background == true || goal.backgroundProblems != nil || goal.dismissedBackgroundProblemKeys != nil {
            let open = goal.parentGoalID == nil && goal.background == true && goal.status == "active"
            let summary = open ? summaries[goal.id] : nil
            let current = open ? view.backgroundProblems(goal, busy: summary?.busy ?? view.goalIsBusy(goal), now: now) : []
            let previous = goal.backgroundProblems ?? []
            let dismissedNow = dismissal?.rootID == goal.id ? dismissal?.key : nil
            var next: [BackgroundProblem] = []
            var added: [BackgroundProblem] = []
            for problem in current where problem.key != dismissedNow && !next.contains(where: { $0.key == problem.key }) {
                let source = checkSources[problem.key]
                let announced = source.flatMap { updated[$0].checkRetryFailureAnnouncedAt }
                var row = BackgroundProblem(kind: problem.kind, key: problem.key, reason: problem.reason, since: now)
                let since = previous.first(where: { $0.key == row.key })?.since ?? announced ??
                    row.notificationGroup.flatMap { key in previous.first { $0.notificationGroup == key }?.since }
                row.since = since ?? now
                next.append(row)
                if since == nil { added.append(row) }
                if let source, announced == nil { updated[source].checkRetryFailureAnnouncedAt = row.since; changed = true }
            }
            var g = updated[i]
            if let dismissedNow {
                g.dismissedBackgroundProblemKeys = (g.dismissedBackgroundProblemKeys ?? []) + [dismissedNow]
                g.lastDismissedBackgroundProblemKey = dismissedNow
            }
            if let keys = g.dismissedBackgroundProblemKeys {
                let live = view.retainedBackgroundProblemKeys(goal)
                let kept = keys.filter(live.contains)
                g.dismissedBackgroundProblemKeys = kept.isEmpty ? nil : kept
            }
            if (next.isEmpty ? nil : next) != goal.backgroundProblems { g.backgroundProblems = next.isEmpty ? nil : next }
            if open, g.surfacedFromBackground != true, !next.isEmpty || (summary?.phase ?? view.phase(of: goal)) == .needsYou { g.surfacedFromBackground = true }
            let goesBack = open && !previous.isEmpty && next.isEmpty && summary?.grouped != true && view.phase(of: goal) != .needsYou
            if !added.isEmpty || goesBack {
                initializeLedger(&g, now: now)
                for problem in added {
                    let entry = GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: BackgroundProblem.entryKind, body: "Out of Background: " + problem.reason, createdAt: now)
                    g.ledgerEntries?.append(entry); alerts.append((goal.id, entry))
                }
                if !added.isEmpty, g.unseenUpdateAt == nil, !isGoalViewed(goal.id) { g.unseenUpdateAt = now }
                if added.isEmpty {
                    let body: String
                    if previous.contains(where: { $0.key == dismissedNow }) {
                        body = "Back in Background: the problem was dismissed."
                    } else if previous.contains(where: { checkSources[$0.key] != nil }) {
                        body = "Back in Background."
                    } else {
                        body = "Back in Background: the problem that brought the goal out is resolved."
                    }
                    g.ledgerEntries?.append(GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: body, createdAt: now))
                }
            }
            if g != updated[i] { updated[i] = g; changed = true }
        }
        guard changed else { return false }
        let before = state.goals
        state.goals = updated
        do { try persist(dismissal == nil ? "goal.background_problems" : "goal.background_problem_dismissed") }
        catch { state.goals = before; throw error }
        for alert in alerts {
            guard let goal = state.goals?.first(where: { $0.id == alert.goalID }) else { continue }
            for (_, listener) in agentPostListeners { listener(goal, alert.entry) }
        }
        return true
    }
}
