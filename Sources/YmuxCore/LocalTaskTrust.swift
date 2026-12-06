import Foundation
import YmuxProtocol

/// A remote goal whose requests for local tasks start on this Mac without asking (#362;
/// docs/local-tasks.md, "Trusted goals"). Only this Mac's UI sets it, it lives only in this Mac's
/// `Snapshot.localTaskTrust`, and nothing sends it over the host API: a remote host or agent can
/// neither set nor read it, and no field of a request or of the host's workspace can make a request
/// start here by itself. The key is this Mac's ID for the host (its Settings entry) and the remote goal's ID.
public struct TrustedLocalTaskGoal: Codable, Equatable, Identifiable, Sendable {
    /// Why a trusted goal's request still waits for the user.
    public enum Asked: String, Codable, Sendable {
        /// It was there when the goal was trusted: trust covers later requests.
        case existing
        /// `LocalTaskRunner.trustedRunLimit` of the goal's requests were already running automatically.
        case limit
        /// No project on this Mac matches the request or the remote goal's project.
        case project
        /// Starting it failed and the user dismissed the attempt.
        case dismissed
    }
    public var hostID: String
    public var goalID: String
    /// For Settings → Remote hosts, while the host is offline.
    public var goalTitle: String
    public var trustedAt: Date
    /// Requests of the goal that go to the user anyway, by task ID.
    public var asked: [String: Asked]
    public var id: String { Self.key(host: hostID, goal: goalID) }
    public static func key(host: String, goal: String) -> String { host + "/" + goal }
    public init(hostID: String, goalID: String, goalTitle: String, trustedAt: Date = Date(), asked: [String: Asked] = [:]) {
        self.hostID = hostID; self.goalID = goalID; self.goalTitle = goalTitle; self.trustedAt = trustedAt; self.asked = asked
    }
}

extension LocalTaskRunner {
    /// A trusted goal's requests running here automatically at once; more wait for the user.
    public static let trustedRunLimit = 2

    // MARK: Trust (this Mac's UI only)

    public var trustedGoals: [TrustedLocalTaskGoal] { local.state.localTaskTrust ?? [] }
    public func trustedGoals(host: String) -> [TrustedLocalTaskGoal] { trustedGoals.filter { $0.hostID == host } }
    public func trust(host: String, goal: String) -> TrustedLocalTaskGoal? {
        let key = TrustedLocalTaskGoal.key(host: host, goal: goal)
        return local.state.localTaskTrust?.first { $0.id == key }
    }
    public func isTrusted(host: String, goal: String) -> Bool { trust(host: host, goal: goal) != nil }

    /// Trusts a remote goal: its lead's later requests start here as Run on This Mac would start them.
    /// The requests it has now (pending or not) still go to the user.
    public func trustGoal(_ goalID: String, on host: RemoteHost) throws {
        guard let goal = host.view.state.goals?.first(where: { $0.id == goalID }) else { throw YmuxError.message("\(host.config.name) no longer has this goal.") }
        guard goal.status != "done" else { throw YmuxError.message("This goal is done; trust ends with it.") }
        guard goal.move == nil else { throw YmuxError.message("This goal is moving; trust it once the move has finished.") }
        guard !isTrusted(host: host.config.id, goal: goalID) else { return }
        let asked = Dictionary((goal.localTasks ?? []).map { ($0.id, TrustedLocalTaskGoal.Asked.existing) }, uniquingKeysWith: { a, _ in a })
        try changeTrust("local_task.trusted") {
            $0.append(TrustedLocalTaskGoal(hostID: host.config.id, goalID: goalID, goalTitle: goal.title, asked: asked))
        }
    }
    /// Stops trusting a goal. Tasks it started keep running; its next request waits for the user.
    public func untrustGoal(host: String, goal: String) throws {
        guard isTrusted(host: host, goal: goal) else { return }
        let key = TrustedLocalTaskGoal.key(host: host, goal: goal)
        try changeTrust("local_task.untrusted") { $0.removeAll { $0.id == key } }
    }
    /// Trust ends with the host's Settings entry (`RemoteHosts.apply`).
    public func pruneTrust(keepingHosts ids: Set<String>) {
        guard trustedGoals.contains(where: { !ids.contains($0.hostID) }) else { return }
        try? changeTrust("local_task.trust_pruned") { $0.removeAll { !ids.contains($0.hostID) } }
    }
    private func changeTrust(_ event: String, _ body: (inout [TrustedLocalTaskGoal]) -> Void) throws {
        let before = local.state.localTaskTrust
        var list = before ?? []
        body(&list)
        local.state.localTaskTrust = list.isEmpty ? nil : list
        do { try local.persist(event) } catch { local.state.localTaskTrust = before; throw error }
        revision += 1
    }
    /// Notes in memory that a trusted goal's request goes to the user; the caller persists.
    func markAsked(host: String, goal: String, task: String, _ reason: TrustedLocalTaskGoal.Asked) {
        let key = TrustedLocalTaskGoal.key(host: host, goal: goal)
        guard let i = local.state.localTaskTrust?.firstIndex(where: { $0.id == key }) else { return }
        local.state.localTaskTrust?[i].asked[task] = reason
    }

    // MARK: What the page says

    /// The record started this request without the user's click (#362).
    public func startedAutomatically(host: String, task: String) -> Bool { run(host: host, task: task)?.automatic == true }
    /// A remote lead's "Asked the Mac for a local task" line whose request started here automatically:
    /// it isn't a request for the user (#351), so it doesn't notify. The host's view runs
    /// `autoRunTrusted` before its new posts notify (`watch`).
    public func startedAutomatically(goal: Goal, entry: GoalLedgerEntry, host: String) -> Bool {
        guard entry.kind == GoalNotification.localTaskKind, let task = self.host(host)?.view.localTask(askedIn: entry, of: goal) else { return false }
        return startedAutomatically(host: host, task: task.id)
    }
    /// Why a trusted goal's pending request waits for the user, or nil (not trusted, or it will start).
    public func trustNote(for task: LocalTask, host: String) -> String? {
        guard task.state == .pending, let trust = trust(host: host, goal: task.goalID), let reason = trust.asked[task.id] else { return nil }
        switch reason {
        case .existing: return "This goal is trusted, but this request was already waiting when you trusted it, so it waits for you."
        case .limit: return "This goal is trusted, but \(Self.trustedRunLimit) of its tasks were already running here automatically, so this one waits for you."
        case .project: return "This goal is trusted, but no project on this Mac matches this request, so it waits for you to choose one."
        case .dismissed: return "Starting it automatically failed and you dismissed that attempt, so it waits for you."
        }
    }

    // MARK: Starting trusted goals' requests

    /// Has `host` start the trusted goals' new requests whenever a view from its data is in place,
    /// before that view's posts notify (the app calls it for each host).
    public func watch(_ host: RemoteHost) {
        host.onViewApplied = { [weak self] in self?.autoRunTrusted() }
    }

    /// Starts each trusted goal's new pending requests the way Run on This Mac does: the same claim,
    /// project and model rules and local goal, without the click. At most `trustedRunLimit` of a goal's
    /// automatic tasks run at once; one beyond that, or one without a project here, goes to the user
    /// as any request does. Trust ends when the goal is done, gone from its host, or moved off it.
    /// Acts only on a connected host's fresh view, and only on requests that are in the trusted goal's
    /// own list with that goal's ID (a subgoal's requests aren't covered). Returns the record keys started.
    @discardableResult public func autoRunTrusted() -> [String] {
        guard let trusted = local.state.localTaskTrust, !trusted.isEmpty else { return [] }
        var started: [String] = [], changed = false
        for entry in trusted {
            guard let host = host(entry.hostID), host.link == .connected, host.updatedAt != nil, host.hello?.supports(.goalLocalTasks) == true else { continue }
            let goal = host.view.state.goals?.first { $0.id == entry.goalID }
            guard let goal, goal.status != "done", goal.move?.stage != .moved else {
                local.state.localTaskTrust?.removeAll { $0.id == entry.id }; changed = true
                continue
            }
            let tasks = goal.localTasks ?? []
            // Forget the reasons of requests the goal no longer lists.
            if let i = local.state.localTaskTrust?.firstIndex(where: { $0.id == entry.id }), entry.asked.keys.contains(where: { id in !tasks.contains { $0.id == id } }) {
                local.state.localTaskTrust?[i].asked = entry.asked.filter { id, _ in tasks.contains { $0.id == id } }; changed = true
            }
            guard goal.status == "active", goal.move == nil else { continue }
            for task in tasks where task.state == .pending && task.goalID == entry.goalID {
                guard trust(host: entry.hostID, goal: entry.goalID)?.asked[task.id] == nil, run(host: entry.hostID, task: task.id) == nil else { continue }
                let running = runs.filter { $0.automatic == true && $0.hostID == entry.hostID && $0.remoteGoalID == entry.goalID && [.claiming, .running].contains($0.stage) }.count
                if running >= Self.trustedRunLimit { markAsked(host: entry.hostID, goal: entry.goalID, task: task.id, .limit); changed = true; continue }
                // The lead's suggested model applies once this Mac's models have loaded, as on the card.
                if task.model != nil, local.availableModelChoices.isEmpty { continue }
                // Projects not discovered yet (at launch): wait rather than send it to the user.
                if local.projects.isEmpty { continue }
                guard let project = suggestedProject(for: task, on: host) else { markAsked(host: entry.hostID, goal: entry.goalID, task: task.id, .project); changed = true; continue }
                do {
                    try claim(task, host: host, projectID: project.id, model: suggestedModel(for: task), automatic: true)
                    started.append(LocalTaskRun.key(host: entry.hostID, task: task.id))
                } catch {
                    // Its record couldn't be written: nothing started, and the next view tries again.
                    continue
                }
            }
        }
        // A failed write keeps the change in memory; the next write saves it.
        if changed { try? local.persist("local_task.trust_updated"); revision += 1 }
        return started
    }
}
