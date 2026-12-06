import Foundation

/// Polls the repositories whose issues goals' checks watch (#279) and wakes their leads
/// only when an issue by a trusted author opens or one of them comments, or when polling
/// keeps failing. Polls share `PullRequestWatching`'s bookkeeping (start times, running
/// polls, "Poll now" and the per-host login), under keys that end in " issues".
@MainActor extension Coordinator {
    /// Watches that poll: those of goals that are active with active ancestors.
    func activeIssueWatches() -> [(goal: Goal, check: GoalCheck, watch: IssueWatch)] {
        (state.goals ?? []).filter { $0.status == "active" && goalIsEffectivelyActive($0) }.flatMap { goal in
            goal.checks.compactMap { check in check.issueWatch.map { (goal, check, $0) } }
        }
    }

    /// Called on every maintenance tick, after the pull request watches.
    func issueWatchTick(now: Date = Date()) {
        // One poll per repository, at the shortest interval among the checks that watch it.
        let groups = Dictionary(grouping: activeIssueWatches().map(\.watch), by: \.key)
        for (key, watches) in groups.sorted(by: { $0.key < $1.key }) where pullRequestPollsRunning.count < 4 && !pullRequestPollsRunning.contains(key) {
            guard let repo = watches[0].repository, let interval = watches.map(\.everySeconds).min() else { continue }
            // The login is read once per host: until it is known, one poll of that host at a time.
            if gitHubLogins[repo.host] == nil, pullRequestPollsRunning.contains(where: { $0.hasPrefix(repo.host + "/") }) { continue }
            let last = pullRequestPolls[key] ?? watches.compactMap(\.watch.lastPollAt).max() ?? .distantPast
            if now.timeIntervalSince(last) >= TimeInterval(interval) || pullRequestPollsForced[key]?.isEmpty == false { startIssuePoll(key, repo) }
        }
    }

    func pollIssueWatchNow(_ key: String, checkID: String, repo: GitRepository) {
        pullRequestPollsForced[key, default: []].insert(checkID)
        if !pullRequestPollsRunning.contains(key) { startIssuePoll(key, repo) }
    }

    private func startIssuePoll(_ key: String, _ repo: GitRepository) {
        let started = Date()
        pullRequestPolls[key] = started; pullRequestPollsRunning.insert(key)
        let forced = pullRequestPollsForced.removeValue(forKey: key) ?? []
        let executable = GitHubCLI.executable(override: ghExecutable), login = gitHubLogins[repo.host]
        Task { @MainActor [weak self] in
            let result = await Task.detached { Result { try GitHubCLI.pollIssues(repo, executable: executable, knownLogin: login) } }.value
            guard let self else { return }
            self.pullRequestPollsRunning.remove(key)
            self.applyIssuePoll(key, repo: repo, result: result.map { $0.snapshot }, login: try? result.get().login, startedAt: started, forced: forced)
            if self.pullRequestPollsForced[key]?.isEmpty == false { self.startIssuePoll(key, repo) }
        }
    }

    /// Applies one poll to every check that watches the repository's issues, each with its own filters.
    func applyIssuePoll(_ key: String, repo: GitRepository, result: Result<IssueSnapshot, Error>, login: String?, startedAt: Date, forced: Set<String> = [], now: Date = Date()) {
        if let login { gitHubLogins[repo.host] = login }
        var changed = false, woken: Set<String> = []
        var failing: [String: [(GoalCheck, String)]] = [:]
        for (goal, check, watch) in activeIssueWatches() where watch.key == key {
            guard let i = state.goals?.firstIndex(where: { $0.id == goal.id }), let j = state.goals?[i].checks.firstIndex(where: { $0.id == check.id }) else { continue }
            var updated = watch
            switch result {
            case .success(let snapshot):
                let authors = watch.authors.isEmpty ? [gitHubLogins[repo.host]].compactMap { $0 } : watch.authors
                let lines = IssueLines.lines(snapshot, repo: repo, authors: authors, labels: watch.labels, comments: watch.comments)
                // A wake-up that reached the lead since the last tick moves the baseline first, so the next one shows only what's new.
                let events = state.goals?[i].reviewEvents ?? []
                updated.watch.settle { id in events.first { $0.id == id }.map { ["delivered", "consumed"].contains($0.delivery) } ?? true }
                if updated.watch.absorbRemovals(lines, at: now, startedAt: startedAt) { break }
                let previous = updated.watch
                // No quiet period (#287): the first poll that sees a new issue or comment wakes the lead.
                if let wake = updated.watch.observeAtOnce(lines, at: now, startedAt: startedAt) {
                    let text = Self.issueWakeText(check: check, watch: previous, lines: wake, now: now)
                    if let eventID = queueGoalReview(goal.id, reason: text, evidence: true, tracked: true, reasonLimit: Self.pullRequestWakeLimit) {
                        updated.watch.woke(eventID: eventID, lines: wake, at: now); woken.insert(goal.id)
                        // The new event lists everything since the baseline, so it replaces a waiting one that
                        // hasn't been sent yet. One already sent (or unknown) stays, and the new one follows it.
                        if let waiting = previous.wake?.eventID, events.contains(where: { $0.id == waiting && $0.delivery == "pending" }) {
                            state.goals?[i].reviewEvents?.removeAll { $0.id == waiting }
                        }
                    }
                }
            case .failure(let error):
                if updated.watch.fail(error.localizedDescription, at: now, startedAt: startedAt) { failing[goal.id, default: []].append((check, error.localizedDescription)) }
            }
            if updated != watch { state.goals?[i].checks[j].issueWatch = updated; changed = true }
        }
        for (goalID, checks) in failing {
            let names = checks.map { "\u{201C}\($0.0.condition)\u{201D}" }.joined(separator: ", ")
            let text = "A watched repository's issues can't be polled: \(names)\nrepo: \(checks[0].0.issueWatch?.repo ?? key)\n\(LineWatch.failureLimit) polls in a row failed. Last error: \(checks[0].1)\n\nymux keeps polling and wakes you about this again only after a poll succeeds. The check's next_check_at still applies."
            if queueGoalReview(goalID, reason: PromptText.neutralized(text), evidence: true, tracked: true, reasonLimit: Self.pullRequestWakeLimit) != nil { woken.insert(goalID) }
        }
        guard changed else { return }
        persistInBackground(woken.isEmpty ? "goal.issue_watch_polled" : "goal.issue_watch_changed")
        for goalID in woken { if let manager = state.goals?.first(where: { $0.id == goalID })?.managerID { wakeInbox(manager) } }
    }

    /// How an issue watch's wake-ups begin, so a turn's prompt can carry them.
    nonisolated static let issueWakePrefix = "A watched repository's issues "

    /// The wake-up the lead gets: the line diff, with no text other people wrote.
    nonisolated static func issueWakeText(check: GoalCheck, watch: LineWatch, lines: [String], now: Date) -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        let diff = LineWatch.diff(from: watch.baseline ?? [], to: lines)
        var shown = Array(diff.prefix(pullRequestDiffLines)), size = 0
        shown = shown.prefix { line in size += line.count + 1; return size <= pullRequestWakeLimit - 1200 }
        var text = issueWakePrefix + "changed: \(check.condition)\nrepo: \(check.issueWatch?.repo ?? "")\n"
        text += "baseline: \(watch.baselineAt.map(formatter.string) ?? "unknown") -> now \(formatter.string(from: now))\n\n"
        text += shown.joined(separator: "\n")
        if diff.count > shown.count { text += "\n… \(diff.count - shown.count) more changed line\(diff.count - shown.count == 1 ? "" : "s"); list the issues yourself for the rest." }
        text += "\n\nRead the issues and comments with gh. Comments your own gh login posted are listed too. Closed issues don't wake you. ymux wakes you as soon as a poll sees a change, so a later wake-up can repeat lines you already have. The baseline moves to these lines after delivery is confirmed."
        return PromptText.neutralized(text)
    }
}
