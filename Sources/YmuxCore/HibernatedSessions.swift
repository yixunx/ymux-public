import Foundation
import YmuxProtocol

/// Hibernation (#390): an idle agent's process is ended or its Codex thread unloaded,
/// then its conversation is resumed when there's work for it. A hibernated agent is an Idle one: its goal,
/// inbox, team and conversation stay as they are, and `Session.hibernatedAt` is saved, so that a
/// restart of ymux doesn't start it either.
///
/// Going down, in `hibernate`: the cheap conditions (`HibernationFacts`), then the files, then the
/// plugin, which holds off ymux's prompts meanwhile (`quiesce`). Once it answered, without letting
/// anything else run: all conditions again, save, hang up. Not saved or no longer safe: released.
///
/// Coming back, in `wake`: one task per agent, a few at a time. Work for a hibernated agent stays
/// pending until the agent is connected; only then is anything marked as being sent
/// (`readyForDelivery`, and `send` before its receipt). So quitting or crashing anywhere in
/// between neither loses a message nor makes one uncertain.
@MainActor final class HibernationState {
    /// Agents being asked to hold still, up to the stop, and the attempt.
    var stopping: [String: Task<Void, Never>] = [:]
    /// Stopped, and not gone yet: the processes each agent had then, not one it was given since.
    var exiting: [String: Set<pid_t>] = [:]
    /// Those that got work meanwhile, so the attempt must give up.
    var wanted: Set<String> = []
    /// Work being handed to an agent, or about to be, by how many callers.
    var work: [String: Int] = [:]
    /// The wake of each agent that's being started.
    var wakes: [String: Task<Void, Error>] = [:]
    var wakesRunning = 0
    var wakeQueue: [(id: String, start: CheckedContinuation<Void, Never>)] = []
    /// Failed wakes: how often, when to try again, and why.
    var failures: [String: (attempts: Int, next: Date, reason: String)] = [:]
    /// Don't look at these again before then.
    var retryAfter: [String: Date] = [:]
    /// What its files or its plugin said when it was last asked, while nothing it rests on has
    /// changed (#390): shown in `why_not`, and forgotten (so asked again at the next scan) when a
    /// turn starts or ends, it connects, its queue or work changes, or its history file does.
    var refused: [String: (blocker: HibernationBlocker, history: HistoryStamp?)] = [:]
    /// The history file read for the attempt under way.
    var read: [String: HistoryStamp] = [:]
    /// Hung up, but not gone in time: no other agent is hibernated while one of these is there.
    var lingering: [String: Set<pid_t>] = [:]
    var lastViewed: [String: Date] = [:]
    var nextScan = Date.distantPast
    /// Why each agent was last kept awake, so that the log says it once.
    var loggedBlocker: [String: HibernationBlocker.Kind] = [:]
    var enabledScan: TimeInterval = 10
    var exitWait: TimeInterval = 10
    var holdMilliseconds = 3000
    /// How long a woken agent's plugin has, after ymux answered its `ready`, to poll (#405).
    var heartbeatWait: TimeInterval = 30
    /// How often a wake looks again whether the computer is fully awake (#405).
    var fullWakePoll: TimeInterval = 1
    /// The wall clock, and time the Mac was awake (`systemUptime` doesn't count sleep): a wall clock
    /// that ran ahead of it means the Mac slept in between.
    var clocks: () -> (wall: Date, awake: TimeInterval) = { (Date(), ProcessInfo.processInfo.systemUptime) }
    /// The clocks and whether the Mac was fully awake at the last maintenance tick (`notePower`).
    var lastPowerCheck: (wall: Date, awake: TimeInterval, fullyAwake: Bool)?
    /// When the Mac last became fully awake after sleep or a DarkWake, or got its network back (#412):
    /// a check ask that failed before then goes out again at once, not after its backoff.
    var lastWakeOrReconnect: Date?
    var online: Bool?
    /// Agents whose wake was ended by Restart lead: whoever waited for it waits for the next (#405).
    var superseded: Set<String> = []
}

/// A conversation's history file as it was when it was read, before quiescing the agent.
struct HistoryStamp: Equatable, Sendable {
    let url: URL
    let size: UInt64
    let modified: Date
    init?(_ url: URL) {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path), let modified = values[.modificationDate] as? Date,
              let size = (values[.size] as? NSNumber)?.uint64Value ?? (values[.size] as? UInt64) ?? (values[.size] as? Int).map(UInt64.init) else { return nil }
        self.url = url; self.size = size; self.modified = modified
    }
    var changed: Bool { HistoryStamp(url) != self }
}

public enum WakeReason: Sendable {
    /// The user resumed the agent or wrote to it.
    case user
    /// A caller waits for it to hand over work.
    case work
    /// Work is pending, and delivered once it's awake.
    case pending
    /// Only to keep its conversation's file from being deleted as old.
    case keepAlive
    var urgent: Bool { self == .user }
}

/// Waking one failed before its process started, or it can't be started at all.
struct CannotWake: LocalizedError, NothingDelivered {
    let message: String
    var errorDescription: String? { message }
}

@MainActor extension Coordinator {
    static let wakeConcurrency = 4
    /// Between attempts to start an agent for pending work that failed to start.
    nonisolated static func wakeDelay(attempts: Int) -> TimeInterval { [60, 120, 300, 900, 1800][min(max(attempts, 1), 5) - 1] }

    // MARK: Facts

    /// Shared only within one synchronous scan. A manual check and each recheck
    /// after an await get fresh facts, including the external terminal marker.
    struct HibernationScan {
        var viewed: Set<String>?
        var top: String?
        var terminalMarkers: Set<String>?
        var receipts: [String: Date] = [:]
        var undelivered = Set<String>(), questions = Set<String>(), asking = Set<String>()
        var moving = Set<String>(), tools = Set<String>(), subagents = Set<String>()
        var goals: [String: HibernationFacts.GoalFacts] = [:]
    }

    func hibernationScan(viewed: Set<String>?, only session: Session? = nil) -> HibernationScan {
        let view = self.view
        var scan = HibernationScan(viewed: viewed, top: view.topManager?.id)
        scan.questions = Set(attention.map(\.sessionID))
        scan.subagents = sessionsRunningSubagents
        for key in claudeToolTasks {
            // Key is provider:thread:call. The call ID may itself contain colons.
            let parts = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3 { scan.tools.insert(parts[0] + ":" + parts[1]) }
        }
        for receipt in state.receipts { scan.receipts[receipt.sessionID] = receipt.time }
        for update in state.supervisorUpdates ?? [] where update.retiredAt == nil && (update.delivery == "pending" || update.delivery == "sending") {
            scan.undelivered.insert(update.managerID)
        }
        for move in activeMoves {
            if let mark = view.indexedGoal(move.rootGoalID)?.move, mark.stage != .moved { scan.moving.formUnion(move.sessionIDs) }
        }
        // As in goalInputSessions: workers and the current coordinator, then
        // propagate each question up the family, visiting each ancestor at most once.
        for id in scan.questions {
            guard let s = view.indexedSession(id), !s.archived else { continue }
            for gid in [s.goalID, s.coordinatorGoalID].compactMap({ $0 }) {
                guard var goal = view.indexedGoal(gid), goal.status != "done", s.goalID == gid || goal.managerID == id else { continue }
                while scan.asking.insert(goal.id).inserted, let parent = goal.parentGoalID.flatMap(view.indexedGoal) { goal = parent }
            }
        }
        let focus = session.flatMap { view.goalID(of: $0) }
        // Build parents before their children. Missing parents and cycles are paused.
        for goal in state.goals ?? [] {
            if goal.status != "done", goal.reviewState != "none" { scan.undelivered.insert(goal.managerID) }
            if session != nil && goal.id != focus { continue }
            if scan.goals[goal.id] != nil { continue }
            var path = [goal], seen = Set<String>()
            while let parent = path.last?.parentGoalID, scan.goals[parent] == nil, seen.insert(parent).inserted,
                  let ancestor = view.indexedGoal(parent) { path.append(ancestor) }
            for member in path.reversed() {
                let parent = member.parentGoalID.flatMap { scan.goals[$0] }
                let above = member.parentGoalID == nil || (parent?.status == "active" && member.parentGoalID.flatMap(view.indexedGoal)?.move == nil)
                scan.goals[member.id] = HibernationFacts.GoalFacts(
                    status: above ? member.status : "paused", snoozedUntil: member.snoozedUntil,
                    background: member.parentGoalID == nil ? member.background == true : parent?.background == true,
                    workState: view.goalWorkState(member), asking: scan.asking.contains(member.id),
                    localTask: member.localTaskFor != nil || !view.openLocalTasks(member).isEmpty,
                    replacingLead: member.ownerReplacementGeneration != nil || (member.automaticOwner == true && view.goalOwner(member) == nil) || member.ownerSetupError != nil,
                    nextCheck: member.checks.map(\.nextCheck).min())
            }
        }
        return scan
    }

    private func hibernationConnected(_ s: Session, now: Date) -> Bool {
        let id = s.id
        switch s.provider {
        case .codex: return canStartWork && !deferredThreads.contains(id)
        case .agy: return agyACPSessions[id]?.connected == true && agyACPSessions[id]?.client.isRunning == true
        case .claude, .pi: return claudeReady.contains(id) && now.timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10
        }
    }

    func hibernationFacts(_ s: Session, now: Date = Date(), scan shared: HibernationScan? = nil) -> HibernationFacts {
        let id = s.id, view = self.view
        let scan = shared ?? hibernationScan(viewed: viewedTerminals?(), only: s)
        let goal = view.goalID(of: s).flatMap(view.indexedGoal)
        let role: HibernationFacts.Role
        if s.isSideChat { role = .other("Side chats stay running.") }
        else if s.isQuickChat || s.isStandalone { role = .other("Quick chats and standalone agents stay running.") }
        else if s.id == scan.top { role = .other("The goal manager stays running.") }
        else if s.isGoalManager { role = .manager }
        else if let goal, s.coordinatorGoalID == goal.id, view.isGoalOwner(s, of: goal), goal.automaticOwner == true { role = .lead }
        else if !s.manager, s.coordinatorGoalID == nil, goal != nil { role = .worker }
        else { role = .other("It's neither a goal's lead nor a worker of one.") }
        let goalBusy = goal.map { goalWorkTasks[$0.id] != nil || provisioningGoals.contains($0.id) } ?? false
        let dispatching = inFlight.contains(id) || sendingReviewsTo.contains(id) || switchingModels.contains(id) || hibernation.work[id] != nil
            || hibernation.wanted.contains(id) || wakingSessionIDs.contains(id) || goalAgentStops[id] != nil || pendingTerminalParking.contains(id) || (s.coordinatorGoalID != nil && goalBusy)
        let started = terminalStartedAt[id]
        // What was typed to an earlier process went with it.
        let input = terminalInputs[id].flatMap { input in started.map { $0 <= input } ?? true ? input : nil }
        let receipt = scan.receipts[id]
        let used = [s.updatedAt, started, input, receipt, turnStartedAt[id]].compactMap { $0 }.max() ?? now
        let agy = agyACPSessions[id]
        let work: ClaudeSessionWork
        switch s.provider {
        case .codex:
            work = scan.subagents.contains(id) || hasBackgroundWork(s) ? .some(["Codex background work"]) : .none
        case .agy:
            work = agy.map { $0.backgroundTools.isEmpty ? .none : .some(Array(repeating: "Antigravity task", count: $0.backgroundTools.count)) } ?? .none
        case .claude, .pi:
            work = s.provider == .claude ? claudeSessionWork(id, now: now) : (hasBackgroundWork(s) ? .some(["Pi background work"]) : .none)
        }
        let pi = (terminals as? AgentRuns)?.headless[id] as? HeadlessPi
        return HibernationFacts(
            now: now, turnedOn: state.settings.hibernatesIdleAgents, thisHostHibernates: hibernatesOnThisHost, provider: s.provider,
            live: !s.archived && !s.isHistoryOnly && !s.threadID.isEmpty, role: role, goal: goal.flatMap { scan.goals[$0.id] },
            moving: scan.moving.contains(id) || goal?.move != nil,
            connected: hibernationConnected(s, now: now),
            canHold: claudePluginFeatures[id]?.contains("quiesce") == true,
            idle: s.activity == "Idle" && s.activeTurn == nil && !claudeStartingTurns.contains(id) && pi?.compacting != true
                && (s.provider != .agy || (agy?.isIdle == true && UUID(uuidString: s.threadID) != nil)),
            lastTurn: s.reportedTurnID == nil ? .none : ["completed": .completed, "failed": .failed][s.reportedTurnStatus ?? ""] ?? .unfinished,
            work: work,
            canListSchedules: s.provider == .claude && claudePluginFeatures[id]?.contains("cronList") == true,
            permissionMode: { if s.provider == .claude, case .known(let mode) = knownClaudePermissionMode(s) { return .known(mode) }; return .toRead }(),
            question: scan.questions.contains(id), dispatching: dispatching,
            waitingForInbox: inboxWaits[id] != nil || waitingSessionIDs.contains(id),
            toolsRunning: (executingTools[id] ?? 0) > 0 || scan.tools.contains("\(s.provider.rawValue):\(s.threadID)") || (s.provider == .agy && agy?.runningTools.isEmpty == false),
            commandsPending: claudeCommands[id]?.isEmpty == false || claudeCheckpoints[id] != nil,
            externalTerminal: s.terminalPID != nil || (scan.terminalMarkers?.contains("terminal-\(id).pid") != false && externalTerminalIsOpen(id)), restoring: restoringSessionIDs.contains(id) || restoresInFlight.contains(id),
            undelivered: scan.undelivered.contains(id), restarting: restartingAgents.contains(id), queued: claudeQueued[id] != nil, lastUsed: used, lastViewed: hibernation.lastViewed[id], lastInput: input, lastTurnStart: turnStartedAt[id],
            viewed: scan.viewed?.contains(id) ?? true)
    }
    /// Why ymux doesn't hibernate this agent now, as far as that's known without asking it; empty
    /// for one it may hibernate, or that is hibernated.
    public func hibernationBlockers(_ id: String, manual: Bool = false, now: Date = Date()) -> [HibernationBlocker] {
        tracking.access(.host)
        guard let s = state.sessions.first(where: { $0.id == id }), !s.isHibernated else { return [] }
        if hibernation.stopping[id] != nil { return [HibernationBlocker(.stopping, "It's being hibernated.")] }
        return HibernationPolicy.blockers(hibernationFacts(s, now: now), manual: manual)
    }
    /// For `ymux_inspect_session`.
    func hibernationInfo(_ s: Session) -> Any {
        guard s.provider.supportsHibernation else { return NSNull() }
        if s.isHibernated, let since = s.hibernatedAt {
            var info: Object = ["since": HostISO8601().string(from: since), "note": "It hibernated to free memory. It's resumed for a message, an instruction or its goal's next update, and those aren't lost."]
            if let problem = hibernation.failures[s.id]?.reason { info["resume_problem"] = problem }
            return info
        }
        var reasons = hibernationBlockers(s.id).map(\.reason)
        // What its files or plugin said: the cheap conditions don't show it.
        if reasons.isEmpty, let refused = hibernation.refused[s.id] { reasons = [refused.blocker.reason] }
        return ["why_not": reasons] as Object
    }

    // MARK: Hibernating

    /// Looks for an agent to hibernate: at most one at a time, the one idle longest, so that many
    /// idle agents go down one after the other. Runs from `maintenanceTick`.
    func hibernationTick(now: Date = Date()) {
        let viewed = viewedTerminals?()
        if let viewed { for id in viewed { hibernation.lastViewed[id] = now } }
        guard now >= hibernation.nextScan else { return }
        hibernation.nextScan = now.addingTimeInterval(hibernation.enabledScan)
        keepHibernatedConversations(now: now)
        // A history file written since it was read: Claude Code did something (a stat each, no read).
        for (id, refused) in hibernation.refused where refused.history?.changed ?? false { hibernationRecheck(id) }
        guard hibernatesOnThisHost, state.settings.hibernatesIdleAgents, hibernation.stopping.isEmpty, hibernation.exiting.isEmpty, lingeringProcesses().isEmpty else { return }
        // Don't build the index until something could actually need it. These
        // blockers are silent, or were already logged while disconnected.
        let sessions = state.sessions
        let idle = sessions.indices.filter { i in
            let s = sessions[i]
            guard !s.archived, !s.isHibernated, s.activity == "Idle", s.activeTurn == nil,
                  now.timeIntervalSince(s.updatedAt) >= HibernationPolicy.idleTime else { return false }
            if s.provider == .agy && agyACPSessions[s.id]?.isIdle != true { return false }
            return hibernation.loggedBlocker[s.id] != .notConnected || hibernationConnected(s, now: now)
        }
        guard !idle.isEmpty else { return }
        var scan = hibernationScan(viewed: viewed)
        // Don't open hundreds of absent PID files. The final check always
        // probes the marker directly, even when the listing succeeded.
        scan.terminalMarkers = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)).map { Set($0.filter { $0.hasSuffix(".pid") }) }
        let scope: Set<HibernationBlocker.Kind> = [.turnedOff, .otherHost, .notLive, .role, .goal, .notWaiting, .waitsForUser, .localTask, .moving, .replacingLead, .notIdle, .recentlyActive, .dispatching, .tools, .commands]
        var next: (id: String, lastActive: Date)?
        var changes: [String] = []
        for i in idle {
            let s = sessions[i], facts = hibernationFacts(s, now: now, scan: scan)
            let blockers = HibernationPolicy.blockers(facts)
            if let first = blockers.first {
                if !blockers.contains(where: { scope.contains($0.kind) }), let line = changedBlocker(s.id, first) { changes.append(line) }
            } else if hibernation.retryAfter[s.id].map({ $0 <= now }) ?? true, facts.lastActive < (next?.lastActive ?? .distantFuture) {
                next = (s.id, facts.lastActive)
            }
        }
        // On a cold scan hundreds can be disconnected at once. Format the time
        // and open the private log just once, preserving a line per change.
        if !changes.isEmpty {
            let timestamp = HostISO8601().string(from: now)
            HibernationLog.append(changes.map { "\(timestamp) \($0)" }, to: directory.appendingPathComponent("hibernation.log"))
        }
        if let next { startHibernating(next.id) }
    }
    @discardableResult private func startHibernating(_ id: String, manual: Bool = false, failed: ((HibernationBlocker) -> Void)? = nil) -> Task<Void, Never> {
        let task = Task { [weak self] in
            guard let self else { return }
            let blocker = await self.hibernate(id, manual: manual)
            self.hibernation.stopping[id] = nil; self.hibernation.wanted.remove(id)
            let read = self.hibernation.read.removeValue(forKey: id)
            if let blocker {
                // What its files or plugin say changes slowly, so they're asked again after a while, or
                // once something they rest on changed (`hibernationRecheck`); the cheap conditions are looked at again anyway.
                let asked: Set<HibernationBlocker.Kind> = [.turnNotRecorded, .transcript, .busy, .draft, .compacting, .queued, .connectedElsewhere, .ownWork, .workUnknown, .modeDiffers, .stopping]
                if asked.contains(blocker.kind) { self.hibernation.retryAfter[id] = Date().addingTimeInterval(300); self.hibernation.refused[id] = (blocker, read) }
                else { self.hibernation.refused[id] = nil }
                if let line = self.changedBlocker(id, blocker) {
                    HibernationLog.append("\(HostISO8601().string(from: Date())) \(line)", to: self.directory.appendingPathComponent("hibernation.log"))
                }
                failed?(blocker)
            } else { self.hibernation.refused[id] = nil; await self.confirmExit(id) }
            self.hibernation.nextScan = min(self.hibernation.nextScan, Date().addingTimeInterval(2))
        }
        hibernation.stopping[id] = task
        return task
    }
    /// Hibernate Now in the Agent menu.
    public func hibernateNow(_ id: String) async throws {
        guard let s = state.sessions.first(where: { $0.id == id }), !s.isHibernated else { return }
        if let blocker = hibernationBlockers(id, manual: true).first { throw YmuxError.message("Can't hibernate this agent now. " + blocker.reason) }
        var refused: HibernationBlocker?
        await startHibernating(id, manual: true) { refused = $0 }.value
        if let refused { throw YmuxError.message("Can't hibernate this agent now. " + refused.reason) }
    }
    /// Returns why it wasn't hibernated; nil once it is.
    private func hibernate(_ id: String, manual: Bool) async -> HibernationBlocker? {
        func blocker() -> HibernationBlocker? {
            guard let s = state.sessions.first(where: { $0.id == id }) else { return HibernationBlocker(.notLive, "It's gone.") }
            return HibernationPolicy.blockers(hibernationFacts(s), manual: manual).first
        }
        guard let before = state.sessions.first(where: { $0.id == id }) else { return blocker() }
        if let blocker = blocker() { return blocker }
        if before.provider == .agy || before.provider == .codex {
            if before.provider == .agy, agyACPSessions[id]?.isIdle != true {
                return HibernationBlocker(.busy, "Antigravity is busy.")
            }
            guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { return blocker() }
            state.sessions[i].hibernatedAt = Date()
            do { try persist("session.hibernated") }
            catch {
                state.sessions[i] = before
                return HibernationBlocker(.stopping, "ymux couldn't save that: " + error.localizedDescription)
            }
            if before.provider == .codex {
                if embeddedAttachments.contains(id) || terminals?.isRunning(id) == true {
                    parkingTerminals.insert(id); terminals?.stop(id); parkingTerminals.remove(id)
                }
                terminalRelays.removeValue(forKey: id)?.stop()
                unloadThread(of: before)
            } else { closeAgyACP(id, preserveFeed: true) }
            hibernation.loggedBlocker[id] = nil
            return nil
        }
        if before.provider == .pi { return await hibernatePi(before, blocker: blocker) }
        let (files, history, stamp) = await hibernationFiles(before)
        hibernation.read[id] = stamp
        if let blocker = files ?? blocker() { return blocker }
        if let blocker = HibernationPolicy.modeBlocker(KnownPermissionMode.combine(stop: stopMode(before), history: history)) { return blocker }
        let answer: ClaudeQuiesce
        do { answer = try await claudeQuiesce(id, milliseconds: hibernation.holdMilliseconds) }
        catch { return HibernationBlocker(.busy, "It didn't answer: " + error.localizedDescription) }
        // From here to the hang-up nothing else runs on the main actor.
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { return blocker() }
        let current = state.sessions[i]
        var refusal = Task.isCancelled ? HibernationBlocker(.stopping, "ymux is quitting.") : blocker()
        // The mode it's resumed in, from Stop and the history read just now (source 1).
        let mode = KnownPermissionMode.combine(stop: stopMode(current), history: history)
        if refusal == nil { refusal = HibernationPolicy.blockers(answer, mode: mode).first }
        if refusal == nil, current.threadID != before.threadID || current.reportedTurnID != before.reportedTurnID || current.claudeTurnPrompt != before.claudeTurnPrompt {
            refusal = HibernationBlocker(.notIdle, "It worked meanwhile.")
        }
        if refusal == nil {
            state.sessions[i].hibernatedAt = Date()
            if case .known(let known) = mode { state.sessions[i].claudePermissionMode = ClaudePermissionMode(threadID: current.threadID, mode: known) }
            // Not saved, not stopped: after a crash it would be started again for nothing at best.
            do { try persist("session.hibernated") }
            catch { state.sessions[i] = current; refusal = HibernationBlocker(.stopping, "ymux couldn't save that: " + error.localizedDescription) }
        }
        if let refusal {
            // Released before the attempt ends, so that work waiting for it isn't refused by the hold
            // (which also ends by itself).
            try? await releaseClaudeQuiesce(id)
            return refusal
        }
        hangUpHibernatingAgent(current)
        return nil
    }
    private func hibernatePi(_ before: Session, blocker: () -> HibernationBlocker?) async -> HibernationBlocker? {
        let id = before.id, binding = claudePlugins[id]
        guard let (stamp, leaf) = await Task.detached(priority: .utility, operation: { PiNativeSession.savedLeaf(before) }).value else {
            return HibernationBlocker(.transcript, "Pi's saved conversation is missing or incomplete.")
        }
        hibernation.read[id] = stamp
        if let refusal = blocker() { return refusal }
        let report: Object
        do { report = try await claudeCommand(id, operation: "quiesce", fields: ["milliseconds": hibernation.holdMilliseconds], timeout: 15) }
        catch { return HibernationBlocker(.busy, "Pi didn't answer: " + error.localizedDescription) }
        // No suspension between checking the hold, saving and closing the process.
        func stop() -> HibernationBlocker? {
            if let refusal = blocker() ?? HibernationPolicy.piBlocker(report, leaf: leaf) { return refusal }
            guard !Task.isCancelled, let i = state.sessions.firstIndex(where: { $0.id == id }),
                  state.sessions[i].provider == .pi, state.sessions[i].threadID == before.threadID,
                  state.sessions[i].reportedTurnID == before.reportedTurnID, state.sessions[i].piSessionFile == before.piSessionFile,
                  claudePlugins[id] == binding, !stamp.changed else { return HibernationBlocker(.transcript, "Pi's conversation changed during hibernation.") }
            state.sessions[i].hibernatedAt = Date()
            do { try persist("session.hibernated") }
            catch {
                state.sessions[i].hibernatedAt = nil
                return HibernationBlocker(.stopping, "ymux couldn't save that: " + error.localizedDescription)
            }
            hangUpHibernatingAgent(before)
            return nil
        }
        let refusal = stop()
        if refusal != nil, claudePlugins[id] == binding { try? await releaseClaudeQuiesce(id) }
        return refusal
    }
    private func hangUpHibernatingAgent(_ current: Session) {
        let id = current.id
        hibernation.exiting[id] = Set(runningAgentProcesses(current))
        // Its exit is expected, so it stays Idle (as when a finished goal's terminals close).
        parkingTerminals.insert(id); terminals?.hangUp(id); parkingTerminals.remove(id)
        hibernation.loggedBlocker[id] = nil
    }
    /// What `Stop` said the mode is, while it holds.
    private func stopMode(_ s: Session) -> String? { if case .known(let mode) = knownClaudePermissionMode(s) { return mode }; return nil }
    /// Reads the conversation's files off the main actor: whether its last turn's end is recorded,
    /// and the last permission mode Claude Code wrote.
    private func hibernationFiles(_ s: Session) async -> (HibernationBlocker?, ClaudeModeHistory.Reading?, HistoryStamp?) {
        let folder = claudeTurnEndsDirectory(s.id), thread = s.threadID, workspace = s.workspace, projects = claudeProjectsDirectory
        let row = s.claudeTurnPrompt.flatMap { $0.turnID == s.reportedTurnID ? $0.row : nil }
        // What the history must show: the answer of a completed turn, the error of a failed one.
        let failed = s.reportedTurnStatus == "failed"
        // Without a terminal, Claude Code writes no `turn_duration`: its protocol says when a turn ends, and
        // the history must have the last message that came over it.
        let said = s.headless == true ? claudeWorkReports[s.id]?.row ?? "" : nil
        return await Task.detached(priority: .utility) {
            let pending = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.contains { !$0.hasPrefix(".") } ?? FileManager.default.fileExists(atPath: folder.path) // unreadable
            let history = Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects)
            // Before it's read: a write while it's read shows as a change.
            let stamp = history.flatMap(HistoryStamp.init)
            let recorded: Bool
            if let said { recorded = !said.isEmpty && history.map(SessionFeed.lastClaudeRow) == said } else {
                switch row.flatMap({ row in history.flatMap { ClaudeTurnHistory.ending(of: row, in: $0) } }) {
                case .answer?: recorded = !failed
                case .apiError?: recorded = failed
                case nil: recorded = false
                }
            }
            return (HibernationPolicy.blockers(turnEndsPending: pending, turnInHistory: recorded).first, history.flatMap { ClaudeModeHistory.last(in: $0, thread: thread) }, stamp)
        }.value
    }
    /// After a SIGHUP exit Claude Code's last row is the mode it ended in; that's the one it's woken in.
    private func noteModeAtExit(_ id: String) async {
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider == .claude, s.isHibernated else { return }
        let thread = s.threadID, workspace = s.workspace, projects = claudeProjectsDirectory
        let reading = await Task.detached(priority: .utility) { Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects).flatMap { ClaudeModeHistory.last(in: $0, thread: thread) } }.value
        guard let reading, !reading.changing, let i = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[i].isHibernated,
              state.sessions[i].threadID == thread, state.sessions[i].claudePermissionMode?.mode != reading.mode else { return }
        logHibernation(id, "its permission mode at exit was \(reading.mode), not \(state.sessions[i].claudePermissionMode?.mode ?? "known")")
        state.sessions[i].claudePermissionMode = ClaudePermissionMode(threadID: thread, mode: reading.mode)
        saveUI()
    }
    /// Waits until the stopped process is gone. One that isn't in time keeps running: ymux doesn't
    /// kill it, doesn't start another on its conversation (`waitForEarlierAgentProcesses`), and
    /// hibernates no other agent while it's there.
    private func confirmExit(_ id: String) async {
        let stopped = Date()
        while !stillRunning(id, hibernation.exiting[id] ?? []).isEmpty, Date().timeIntervalSince(stopped) < hibernation.exitWait {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
        }
        let left = stillRunning(id, hibernation.exiting.removeValue(forKey: id) ?? [])
        let seconds = String(format: "%.1f", Date().timeIntervalSince(stopped))
        if view.session(id)?.provider == .codex { logHibernation(id, "hibernated; requested thread unload"); return }
        if left.isEmpty { logHibernation(id, "hibernated; its process exited after \(seconds) s"); await noteModeAtExit(id) }
        else {
            hibernation.lingering[id] = left
            logHibernation(id, "hibernated; its process (PID \(left.map(String.init).sorted().joined(separator: ", "))) hasn't exited after \(seconds) s and isn't killed")
        }
    }
    private func stillRunning(_ id: String, _ processes: Set<pid_t>) -> Set<pid_t> {
        processes.isEmpty ? [] : processes.intersection(state.sessions.first { $0.id == id }.map(runningAgentProcesses) ?? [])
    }
    /// The agents whose stopped process is still there.
    func lingeringProcesses() -> Set<String> {
        for (id, processes) in hibernation.lingering where stillRunning(id, processes).isEmpty {
            hibernation.lingering[id] = nil; logHibernation(id, "its earlier process is gone")
        }
        return Set(hibernation.lingering.keys)
    }
    /// Something an earlier answer of its files or plugin rested on changed: they're asked again at
    /// the next scan, and a reason that comes back is logged again.
    func hibernationRecheck(_ id: String) {
        guard hibernation.refused.removeValue(forKey: id) != nil else { return }
        hibernation.retryAfter[id] = nil
        hibernation.loggedBlocker[id] = nil
    }
    func cancelHibernation() {
        for task in hibernation.stopping.values { task.cancel() }
        for task in hibernation.wakes.values { task.cancel() }
    }

    // MARK: Waking

    /// Someone is about to give this agent work: an attempt to hibernate it gives up.
    func beginWork(_ id: String) { hibernation.work[id, default: 0] += 1 }
    func endWork(_ id: String) { hibernation.work[id] = hibernation.work[id].flatMap { $0 > 1 ? $0 - 1 : nil } }

    /// Whether pending work may be handed to this agent now. A hibernated agent is started for it,
    /// and the work stays pending until it's connected; nothing is marked as being sent before that.
    func readyForDelivery(_ id: String) -> Bool {
        // Nothing is sent in a maintenance wake: the turn would fail, or its process couldn't start (#412).
        if systemFullyAwake?() == false { return false }
        if hibernation.stopping[id] != nil { hibernation.wanted.insert(id); if state.sessions.first(where: { $0.id == id })?.isHibernated != true { return false } }
        // Someone who writes to it directly waits for the same start, and goes first.
        if hibernation.work[id] != nil { return false }
        guard state.sessions.first(where: { $0.id == id })?.isHibernated == true else { return true }
        requestWake(id, for: .pending)
        return false
    }
    /// The user began typing a reply to this goal (#390 phase a): its hibernated lead is started now,
    /// so that it's connected by the time the reply is sent, a second or two sooner. Nothing is sent
    /// to it; if no reply comes, it hibernates again after its 15 minutes.
    func wakeAheadOfReply(_ goalID: String) {
        guard hibernatesOnThisHost, let goal = state.goals?.first(where: { $0.id == goalID }), goal.status != "done", goal.move == nil,
              let lead = goalOwner(goal), lead.isHibernated else { return }
        requestWake(lead.id, for: .user)
    }
    /// Starts waking it unless that's under way, or failed so recently that it waits.
    func requestWake(_ id: String, for reason: WakeReason, now: Date = Date()) {
        // One whose process didn't connect isn't started again over it: Restart lead ends it first (#405).
        guard hibernation.wakes[id] == nil, wakeProblem(id, now: now) == nil, !claudeNotConnected.contains(id) else { return }
        Task { [weak self] in try? await self?.wake(id, for: reason) }
    }
    /// Why pending work waits: the last attempt to start the agent failed, and it isn't time for the next.
    func wakeProblem(_ id: String, now: Date = Date()) -> String? {
        hibernation.failures[id].flatMap { now < $0.next ? $0.reason : nil }
    }
    /// Starts a hibernated agent's process and returns once it's connected, at once for any other.
    public func wake(_ id: String, for reason: WakeReason = .user) async throws { _ = try await wakeIfHibernated(id, for: reason) }
    /// Wakes it if it's hibernated, or once an attempt to hibernate it ends in that; false if it kept its process.
    func wakeIfHibernated(_ id: String, for reason: WakeReason) async throws -> Bool {
        // One being stopped is either kept (it has work now) or hibernated in a moment.
        if let stopping = hibernation.stopping[id], state.sessions.first(where: { $0.id == id })?.isHibernated != true {
            hibernation.wanted.insert(id)
            while hibernation.stopping[id] == stopping, state.sessions.first(where: { $0.id == id })?.isHibernated != true { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        guard let s = state.sessions.first(where: { $0.id == id }), s.isHibernated else { return false }
        if let task = hibernation.wakes[id] {
            // The user doesn't wait behind agents started for pending work.
            if reason.urgent, let i = hibernation.wakeQueue.firstIndex(where: { $0.id == id }) {
                hibernation.wakesRunning += 1; hibernation.wakeQueue.remove(at: i).start.resume()
            }
            do { try await task.value; return true }
            catch is CancellationError where hibernation.superseded.contains(id) && !Task.isCancelled { return try await wakeIfHibernated(id, for: reason) }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.hibernation.wakes[id] = nil; self.wakingSessionIDs.remove(id) }
            try await self.startHibernated(id, for: reason)
        }
        hibernation.wakes[id] = task; wakingSessionIDs.insert(id)
        do { try await task.value }
        catch is CancellationError where hibernation.superseded.contains(id) && !Task.isCancelled { return try await wakeIfHibernated(id, for: reason) }
        return true
    }
    /// Restart lead on a hibernated agent whose process ymux started and that didn't connect (#405):
    /// that process is ended and its wake given up, so that the wake that follows starts it afresh.
    /// The next start waits for the process to be gone (`waitForEarlierAgentProcesses`), so there's
    /// never a second one on the conversation; work stays pending until the new one is connected.
    func endUnconnectedProcess(_ id: String) {
        guard state.sessions.first(where: { $0.id == id })?.isHibernated == true, embeddedAttachments.contains(id) || claudeNotConnected.contains(id) else { return }
        hibernation.superseded.insert(id)
        hibernation.wakes[id]?.cancel()
        if agyACPSessions[id] != nil { closeAgyACP(id, preserveFeed: true) }
        parkingTerminals.insert(id); terminals?.stop(id); parkingTerminals.remove(id)
        if claudeStartProblems[id] != nil { claudeStartProblems[id] = nil }
        hibernation.failures[id] = nil
        logHibernation(id, "its process, which hadn't connected, was ended to start it again")
    }
    /// Waits while the computer is in a maintenance wake (#405). A process started then can't connect
    /// before the Mac sleeps again, and the plugin's request then fails only at a later wake. Unknown
    /// (no closure, or nil) doesn't wait. Only a full wake ends the wait: on AC power a DarkWake can
    /// last hours (#412), so time without graphics proves nothing.
    func waitForFullWake(_ id: String) async throws {
        guard systemFullyAwake?() == false else { return }
        logHibernation(id, "resume deferred: dark wake (no graphics)")
        while systemFullyAwake?() == false {
            try await Task.sleep(nanoseconds: UInt64(hibernation.fullWakePoll * 1_000_000_000))
        }
        logHibernation(id, "resumed after dark wake: the Mac is fully awake")
    }
    /// Called on each maintenance tick (#412): notes when the Mac became fully awake, after it slept
    /// (its wall clock ran ahead of its awake time) or after a DarkWake ymux saw.
    func notePower() {
        let now = hibernation.clocks(), fullyAwake = systemFullyAwake?() != false
        defer { hibernation.lastPowerCheck = (now.wall, now.awake, fullyAwake) }
        guard fullyAwake, let last = hibernation.lastPowerCheck else { return }
        let slept = now.wall.timeIntervalSince(last.wall) - (now.awake - last.awake) > 5
        if slept || !last.fullyAwake { hibernation.lastWakeOrReconnect = now.wall }
    }
    /// The Mac's network went away or came back (#412). Coming back is like a full wake: failed
    /// check asks go out again at once.
    public func noteNetwork(online: Bool) {
        if online, hibernation.online == false { hibernation.lastWakeOrReconnect = hibernation.clocks().wall }
        hibernation.online = online
    }
    /// ymux answered its plugin's `ready`; it's connected once the plugin polls (#405).
    private func waitForFirstHeartbeat(_ id: String) async throws {
        let deadline = Date().addingTimeInterval(hibernation.heartbeatWait)
        while let s = state.sessions.first(where: { $0.id == id }), s.isHibernated {
            guard claudeReady.contains(id) else { throw ClaudeNotConnected(message: claudeLaunchFailures.removeValue(forKey: id) ?? "\(s.provider.title) exited before it finished connecting to ymux.", exited: true) }
            guard Date() < deadline else { claudeNotConnected.insert(id); throw ClaudeNotConnected(message: Self.notConnectedMessage(s)) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    private func startHibernated(_ id: String, for reason: WakeReason) async throws {
        try await waitForFullWake(id)
        let began = Date()
        await takeWakeTurn(id, urgent: reason.urgent)
        defer { endWakeTurn() }
        do {
            try Task.checkCancellation()
            // It may have gone back to sleep while this waited for its turn.
            try await waitForFullWake(id)
            try ensureSessionNotMoving(id)
            guard let s = state.sessions.first(where: { $0.id == id }), s.isHibernated else { return }
            guard s.provider != .claude || claudeNativeTranscript(s.threadID) != nil else { throw CannotWake(message: claudeConversationGoneMessage(s)) }
            // Its earlier start's process runs and never connected: waiting for it again can't help (#405).
            if claudeNotConnected.contains(id) { throw ClaudeNotConnected(message: claudeStartProblems[id] ?? Self.notConnectedMessage(s)) }
            if s.provider == .codex {
                guard try await restoreIfNeeded(id, wakingCodex: true) else { throw YmuxError.message("Codex couldn't resume this conversation. Check its connection and try again.") }
            } else if s.provider == .agy {
                _ = try await ensureAgyACP(id)
            } else {
                try await ensureTerminalCLI(id)
                try await waitForFirstHeartbeat(id)
            }
        } catch {
            guard state.sessions.first(where: { $0.id == id })?.isHibernated == true, !Task.isCancelled, !(error is GoalMoving) else { throw error }
            noteWakeFailed(id, error); throw error
        }
        logHibernation(id, String(format: "awake after %.1f s (%@)", Date().timeIntervalSince(began), String(describing: reason)))
        // What was pending goes out now rather than at the next tick.
        if let goal = state.sessions.first(where: { $0.id == id })?.coordinatorGoalID { scheduleGoalWork(goal) }
    }
    func claudeConversationGoneMessage(_ s: Session) -> String {
        "Claude Code's saved conversation for \(s.title) is gone, so this agent can't be resumed. Claude Code deletes conversations that weren't used for 30 days. "
            + (s.coordinatorGoalID != nil ? "Choose Start New Lead in its panel; the goal's discussion and updates are kept." : "Archive it, and its lead can start a new one.")
    }
    private func noteWakeFailed(_ id: String, _ error: Error, now: Date = Date()) {
        // ensureTerminalCLI explains a terminal that asks something better than its own error does.
        let message = error is CannotWake ? error.localizedDescription : claudeStartProblems[id] ?? error.localizedDescription
        let before = hibernation.failures[id], attempts = (before?.attempts ?? 0) + 1
        hibernation.failures[id] = (attempts, now.addingTimeInterval(Self.wakeDelay(attempts: attempts)), message)
        // One that only didn't connect is restarted by the watchdog (#406): nothing for the user to do.
        if !(claudeNotConnected.contains(id) && message == state.sessions.first(where: { $0.id == id }).map(Self.notConnectedMessage)) { claudeStartProblems[id] = message }
        if error is CannotWake { lostConversationIDs.insert(id) } else { lostConversationIDs.remove(id) }
        if before?.reason != message { logHibernation(id, "couldn't be resumed (\(error is CannotWake ? "no conversation" : "not connected")); work for it stays pending") }
    }
    /// It connected, whoever started it. The caller saves.
    func noteAwake(_ index: Int) {
        let id = state.sessions[index].id
        if let since = state.sessions[index].hibernatedAt {
            state.sessions[index].hibernatedAt = nil
            logHibernation(id, "connected, hibernated for \(Int(Date().timeIntervalSince(since) / 60)) min")
        }
        lostConversationIDs.remove(id)
        if hibernation.failures.removeValue(forKey: id) != nil { claudeStartProblems[id] = nil }
    }
    /// Start New Lead, for a hibernated lead whose conversation is gone.
    public func startNewLead(insteadOf id: String) throws {
        guard let goal = (state.goals ?? []).first(where: { $0.managerID == id }) else { throw YmuxError.message("This agent leads no goal") }
        try replaceGoalOwner(goal.id, expectedRevision: goal.revision)
        hibernation.failures[id] = nil; lostConversationIDs.remove(id); claudeStartProblems[id] = nil
    }
    /// At most `wakeConcurrency` start at once for pending work; the user's start at once.
    private func takeWakeTurn(_ id: String, urgent: Bool) async {
        if urgent || hibernation.wakesRunning < Self.wakeConcurrency { hibernation.wakesRunning += 1; return }
        await withCheckedContinuation { hibernation.wakeQueue.append((id, $0)) }
    }
    private func endWakeTurn() {
        hibernation.wakesRunning -= 1
        while hibernation.wakesRunning < Self.wakeConcurrency, !hibernation.wakeQueue.isEmpty {
            hibernation.wakesRunning += 1
            hibernation.wakeQueue.removeFirst().start.resume()
        }
    }
    /// Claude Code deletes conversations whose file wasn't written for 30 days; resuming one writes
    /// it. Nothing is asked of the agent, which hibernates again later. One at a time.
    private func keepHibernatedConversations(now: Date) {
        guard hibernation.wakes.isEmpty else { return }
        if let next = state.sessions.first(where: {
            $0.provider == .claude && $0.isHibernated && now.timeIntervalSince($0.hibernatedAt ?? now) > HibernationPolicy.keepAlive
                && wakeProblem($0.id, now: now) == nil && !isOnFinishedGoal($0) && movingMark(ofSession: $0.id) == nil
        }) { requestWake(next.id, for: .keepAlive, now: now) }
    }

    // MARK: Log

    /// `hibernation.log` in the data folder: when agents were hibernated, resumed or kept awake and
    /// why. Session IDs and times only, nothing of a conversation.
    func logHibernation(_ id: String, _ text: String) {
        HibernationLog.append("\(HostISO8601().string(from: Date())) \(id.prefix(8)) \(text)", to: directory.appendingPathComponent("hibernation.log"))
    }
    private func changedBlocker(_ id: String, _ blocker: HibernationBlocker) -> String? {
        guard hibernation.loggedBlocker[id] != blocker.kind else { return nil }
        hibernation.loggedBlocker[id] = blocker.kind
        return "\(id.prefix(8)) kept awake: \(blocker.kind.rawValue)"
    }
}

extension WorkspaceView {
    /// Shown as hibernated: it has no process, and none is being started.
    public func showsHibernated(_ s: Session) -> Bool { s.isHibernated && !wakingSessionIDs.contains(s.id) && !embeddedAttachments.contains(s.id) }
    /// What a hibernated agent's mark says; nil for any other.
    public func hibernationNote(_ s: Session, now: Date = Date()) -> String? {
        showsHibernated(s) ? s.hibernatedAt.map { Self.hibernationNote(since: $0, waitsForYou: waitsForYourReply(s), now: now) } : nil
    }
    /// The lead of a goal waiting for the user (#390 phase a): their reply resumes it.
    public func waitsForYourReply(_ s: Session) -> Bool {
        guard let id = s.coordinatorGoalID, let goal = state.goals?.first(where: { $0.id == id }), goal.status != "done" else { return false }
        return isGoalOwner(s, of: goal) && goalWorkState(goal) == .human
    }
    public static func hibernationNote(since: Date, waitsForYou: Bool = false, now: Date = Date()) -> String {
        let minutes = Int(now.timeIntervalSince(since) / 60)
        let ago = minutes < 1 ? "just now" : minutes < 60 ? "\(minutes) min ago" : minutes < 1440 ? "\(minutes / 60) h ago" : "\(minutes / 1440) d ago"
        return "Hibernated \(ago) to free memory. " + (waitsForYou ? "Your reply resumes it." : "It resumes when there's work.")
    }
}

enum HibernationLog {
    static let limit = 256 * 1024
    static func append(_ line: String, to url: URL) { append([line], to: url) }
    static func append(_ lines: [String], to url: URL) {
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit, let data = try? Data(contentsOf: url) {
            // The newer half, from a line's start.
            let half = data.suffix(limit / 2)
            let kept = half.firstIndex(of: UInt8(ascii: "\n")).map { half[half.index(after: $0)...] } ?? half[...]
            try? Data(kept).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        let text = lines.map { $0.replacingOccurrences(of: "\n", with: " ") + "\n" }.joined()
        try? handle.write(contentsOf: Data(text.utf8))
    }
}
