import Foundation

extension GoalCheck {
    /// How `ymux_read_goal` and `ymux_update_goal` show a check; `id` keeps a watch's baseline across updates (#257).
    var info: Object {
        var info: Object = ["id": id, "condition": condition, "check_method": method, "next_check_at": ISO8601DateFormatter().string(from: nextCheck)]
        if let prWatch { info["pr_watch"] = prWatch.info }
        if let issueWatch { info["issue_watch"] = issueWatch.info }
        return info
    }
}

/// Polls the pull requests that goals' checks watch (#257) and wakes their leads
/// only when the lines change, or when polling keeps failing.
@MainActor extension Coordinator {
    /// Watches that poll: those of goals that are active with active ancestors.
    func activePullRequestWatches() -> [(goal: Goal, check: GoalCheck, watch: PullRequestWatch)] {
        (state.goals ?? []).filter { $0.status == "active" && goalIsEffectivelyActive($0) }.flatMap { goal in
            goal.checks.compactMap { check in check.prWatch.map { (goal, check, $0) } }
        }
    }

    /// Called on every maintenance tick: moves baselines whose wake-ups arrived and
    /// starts the polls that are due. All due watches poll after a restart or sleep.
    func pullRequestWatchTick(now: Date = Date()) {
        settlePullRequestWatches()
        // One poll per pull request, at the shortest interval among the checks that watch it.
        let groups = Dictionary(grouping: activePullRequestWatches().map(\.watch), by: \.key)
        for (key, watches) in groups.sorted(by: { $0.key < $1.key }) where pullRequestPollsRunning.count < 4 && !pullRequestPollsRunning.contains(key) {
            guard let pr = watches[0].pullRequest, let interval = watches.map(\.everySeconds).min() else { continue }
            // The login is read once per host: until it is known, one poll of that host at a time.
            let host = pr.repository.host
            if gitHubLogins[host] == nil, pullRequestPollsRunning.contains(where: { $0.hasPrefix(host + "/") }) { continue }
            let last = pullRequestPolls[key] ?? watches.compactMap(\.watch.lastPollAt).max() ?? .distantPast
            if now.timeIntervalSince(last) >= TimeInterval(interval) || pullRequestPollsForced[key]?.isEmpty == false { startPullRequestPoll(key, pr) }
        }
    }

    /// The user's "Poll now": polls at once; wakes the lead only if the lines changed,
    /// without waiting for the quiet period.
    public func pollPullRequestWatchNow(goalID: String, checkID: String) {
        // A script trigger's "Poll now" too.
        if let entry = activeScriptWaits().first(where: { $0.goal.id == goalID && $0.check.id == checkID }) {
            let key = entry.wait.key(version: entry.version.version)
            pullRequestPollsForced[key, default: []].insert(checkID)
            if !pullRequestPollsRunning.contains(key) { startTriggerPoll(key, entry.version, args: entry.wait.args) }
            return
        }
        // An issue watch's "Poll now" too (#279).
        if let entry = activeIssueWatches().first(where: { $0.goal.id == goalID && $0.check.id == checkID }), let repo = entry.watch.repository {
            return pollIssueWatchNow(entry.watch.key, checkID: checkID, repo: repo)
        }
        guard let entry = activePullRequestWatches().first(where: { $0.goal.id == goalID && $0.check.id == checkID }), let pr = entry.watch.pullRequest else { return }
        pullRequestPollsForced[entry.watch.key, default: []].insert(checkID)
        if !pullRequestPollsRunning.contains(entry.watch.key) { startPullRequestPoll(entry.watch.key, pr) }
    }
    public func pullRequestPollIsRunning(_ check: GoalCheck) -> Bool { check.polledWatch.map { pullRequestPollsRunning.contains($0.key) } ?? false }

    private func startPullRequestPoll(_ key: String, _ pr: PullRequest) {
        let started = Date()
        pullRequestPolls[key] = started; pullRequestPollsRunning.insert(key)
        let forced = pullRequestPollsForced.removeValue(forKey: key) ?? []
        let executable = GitHubCLI.executable(override: ghExecutable), login = gitHubLogins[pr.repository.host]
        Task { @MainActor [weak self] in
            let result = await Task.detached { Result { try GitHubCLI.poll(pr, executable: executable, knownLogin: login) } }.value
            guard let self else { return }
            self.pullRequestPollsRunning.remove(key)
            self.applyPullRequestPoll(key, pr: pr, result: result.map { $0.snapshot }, login: try? result.get().login, startedAt: started, forced: forced)
            // A "Poll now" that came while this poll was running gets a poll of its own.
            if self.pullRequestPollsForced[key]?.isEmpty == false { self.startPullRequestPoll(key, pr) }
        }
    }

    /// Applies one poll to every check that watches the pull request, each with its own filters.
    func applyPullRequestPoll(_ key: String, pr: PullRequest, result: Result<PullRequestSnapshot, Error>, login: String?, startedAt: Date, forced: Set<String> = [], now: Date = Date()) {
        if let login { gitHubLogins[pr.repository.host] = login }
        var changed = false, woken: Set<String> = []
        var failing: [String: [(GoalCheck, String)]] = [:]
        for (goal, check, watch) in activePullRequestWatches() where watch.key == key {
            guard let i = state.goals?.firstIndex(where: { $0.id == goal.id }), let j = state.goals?[i].checks.firstIndex(where: { $0.id == check.id }) else { continue }
            var updated = watch
            switch result {
            case .success(let snapshot):
                let lines = PullRequestLines.lines(snapshot, pr: pr, filters: .init(watch, ownLogin: gitHubLogins[pr.repository.host]))
                let previous = updated.watch
                if let wake = updated.watch.observe(lines, at: now, startedAt: startedAt, force: forced.contains(check.id)) {
                    let text = Self.pullRequestWakeText(check: check, watch: previous, lines: wake, now: now)
                    if let eventID = queueGoalReview(goal.id, reason: text, evidence: true, tracked: true, reasonLimit: Self.pullRequestWakeLimit) {
                        updated.watch.woke(eventID: eventID, lines: wake, at: now); woken.insert(goal.id)
                    }
                }
            case .failure(let error):
                if updated.watch.fail(error.localizedDescription, at: now, startedAt: startedAt) { failing[goal.id, default: []].append((check, error.localizedDescription)) }
            }
            if updated != watch { state.goals?[i].checks[j].prWatch = updated; changed = true }
        }
        // Failures wake each goal's lead once, for all its checks of this pull request.
        for (goalID, checks) in failing {
            let names = checks.map { "\u{201C}\($0.0.condition)\u{201D}" }.joined(separator: ", ")
            let text = "A watched PR can't be polled: \(names)\npr: \(checks[0].0.prWatch?.url ?? key)\n\(LineWatch.failureLimit) polls in a row failed. Last error: \(checks[0].1)\n\nymux keeps polling and wakes you about this again only after a poll succeeds. The check's next_check_at still applies."
            if queueGoalReview(goalID, reason: PromptText.neutralized(text), evidence: true, tracked: true, reasonLimit: Self.pullRequestWakeLimit) != nil { woken.insert(goalID) }
        }
        guard changed else { return }
        persistInBackground(woken.isEmpty ? "goal.pr_watch_polled" : "goal.pr_watch_changed")
        for goalID in woken { if let manager = state.goals?.first(where: { $0.id == goalID })?.managerID { wakeInbox(manager) } }
    }

    /// Moves a watch's baseline to the lines of its wake-up once that has reached the lead:
    /// delivered in a turn, consumed by an update at the revision that showed it, or no longer kept.
    func settlePullRequestWatches() {
        var changed = false
        for i in (state.goals ?? []).indices {
            let events = state.goals![i].reviewEvents ?? []
            let delivered = { (id: String) in events.first { $0.id == id }.map { ["delivered", "consumed"].contains($0.delivery) } ?? true }
            // Every trigger's wait: a pull request's, a repository's issues' or a script's.
            for j in state.goals![i].checks.indices where state.goals![i].checks[j].trigger?.watch.wake != nil {
                let settled = state.goals?[i].checks[j].trigger?.watch.settle(delivered: delivered) ?? false
                changed = changed || settled
            }
        }
        if changed { persistInBackground("goal.pr_watch_settled") }
    }

    nonisolated static let pullRequestWakeLimit = 6000
    /// How a watch's wake-ups begin, so a turn's prompt can carry them.
    nonisolated static let pullRequestWakePrefix = "A watched PR "
    /// A watch's wake-up, which the review prompt carries: a pull request's (#257) or a repository's issues' (#279).
    /// A script trigger's too, and its failure notes, as a pull request's are.
    nonisolated static func carriesWatchWake(_ reason: String) -> Bool {
        reason.hasPrefix(pullRequestWakePrefix) || reason.hasPrefix(issueWakePrefix) || reason.hasPrefix(triggerWakePrefix) || reason.hasPrefix(triggerFailurePrefix)
    }
    nonisolated static let pullRequestDiffLines = 80

    /// The wake-up the lead gets (#257): the line diff, with no text other people wrote.
    nonisolated static func pullRequestWakeText(check: GoalCheck, watch: LineWatch, lines: [String], now: Date) -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        let diff = LineWatch.diff(from: watch.baseline ?? [], to: lines)
        var shown = Array(diff.prefix(pullRequestDiffLines)), size = 0
        shown = shown.prefix { line in size += line.count + 1; return size <= pullRequestWakeLimit - 1200 }
        var text = "A watched PR changed: \(check.condition)\npr: \(check.prWatch?.url ?? "")\n"
        text += "baseline: \(watch.baselineAt.map(formatter.string) ?? "unknown") -> now \(formatter.string(from: now))\n\n"
        text += shown.joined(separator: "\n")
        if diff.count > shown.count { text += "\n… \(diff.count - shown.count) more changed line\(diff.count - shown.count == 1 ? "" : "s"); read the PR itself for the rest." }
        text += "\n\nThe baseline moves to these lines after delivery is confirmed."
        return PromptText.neutralized(text)
    }
}
