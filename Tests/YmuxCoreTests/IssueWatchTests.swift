import XCTest
@testable import YmuxCore

/// #279: a check that waits for new GitHub issues. ymux polls the open issues with `gh`
/// (a fake here, never the network) and wakes the lead only when an issue by a trusted
/// author opens or one of them comments; closing issues doesn't wake it.
final class IssueWatchTests: XCTestCase {
    let repo = GitRepository(host: "github.com", owner: "o", name: "r")

    func testParse() throws {
        let now = Date()
        let watch = try IssueWatch.parse(["repo": "https://github.com/O/R/issues"], now: now)
        XCTAssertEqual(watch.repo, "https://github.com/o/r"); XCTAssertEqual(watch.repository, repo)
        XCTAssertEqual(watch.key, "github.com/o/r issues")
        XCTAssertEqual(watch.authors, []); XCTAssertEqual(watch.labels, []); XCTAssertTrue(watch.comments)
        XCTAssertEqual(watch.everySeconds, IssueWatch.defaultInterval)
        let short = try IssueWatch.parse(["repo": "o/r", "authors": ["alice", "bob-2"], "labels": ["bug"], "comments": false, "every_seconds": 600], now: now)
        XCTAssertEqual(short.repo, "https://github.com/o/r"); XCTAssertEqual(short.authors, ["alice", "bob-2"]); XCTAssertFalse(short.comments)
        for bad: Object in [["repo": "https://github.com/o"], ["repo": "http://github.com/o/r"], ["repo": "o/r/x"], ["repo": "o/r;rm"], ["repo": "-o/r"],
                            ["repo": "o/r", "authors": ["a b"]], ["repo": "o/r", "authors": "alice"], ["repo": "o/r", "every_seconds": 10],
                            ["repo": "o/r", "comments": "yes"], ["repo": "o/r", "title": "x"], ["repo": "https://github.com/o/r/pull/1"]] {
            XCTAssertThrowsError(try IssueWatch.parse(bad, now: now), "\(bad)")
        }
    }

    func snapshot(_ issues: [(Int, String, [String], [(Int, String)])]) -> IssueSnapshot {
        IssueSnapshot(issues: issues.map { .init(number: $0.0, author: $0.1, labels: $0.2, comments: $0.3.map { .init(id: $0.0, author: $0.1) }) })
    }

    func testLinesKeepTrustedAuthorsOnlyWithoutText() {
        let s = snapshot([(9, "mallory", [], [(90, "me")]), (3, "me", ["bug"], [(31, "mallory"), (30, "Me")]), (5, "ME", ["question"], [])])
        XCTAssertEqual(IssueLines.lines(s, repo: repo, authors: ["me"], labels: [], comments: true),
                       ["repo github.com/o/r", "issue #3 open by me", "issue #3 comment 30 by Me", "issue #5 open by ME"])
        XCTAssertEqual(IssueLines.lines(s, repo: repo, authors: ["me"], labels: ["BUG"], comments: false), ["repo github.com/o/r", "issue #3 open by me"])
        XCTAssertEqual(IssueLines.lines(s, repo: repo, authors: [], labels: [], comments: true), ["repo github.com/o/r"], "nobody trusted, nothing listed")
    }

    func testAbsorbRemovalsMovesTheBaselineWithoutAWake() {
        let t = Date()
        var watch = LineWatch(armedAt: t)
        XCTAssertFalse(watch.absorbRemovals(["a"], at: t), "no baseline yet")
        _ = watch.observe(["a", "b", "c"], at: t)
        XCTAssertTrue(watch.absorbRemovals(["a", "c"], at: t + 60))
        XCTAssertEqual(watch.baseline, ["a", "c"]); XCTAssertEqual(watch.status, .unchanged)
        XCTAssertFalse(watch.absorbRemovals(["a", "c", "d"], at: t + 120), "an added line is a change")
        XCTAssertNotNil(watch.observe(["a", "c", "d"], at: t + 120, force: true))
        watch.woke(eventID: "e", lines: ["a", "c", "d"], at: t + 120)
        // While a wake-up waits, lines dropped from its lines need no wake-up; the baseline moves only on delivery.
        XCTAssertFalse(watch.absorbRemovals(["a"], at: t + 180, startedAt: t - 1), "a poll from before the watch was armed")
        XCTAssertFalse(watch.absorbRemovals(["a", "e"], at: t + 180), "an added line is a change")
        XCTAssertTrue(watch.absorbRemovals(["a", "d"], at: t + 180))
        XCTAssertEqual(watch.baseline, ["a", "c"]); XCTAssertEqual(watch.wake?.lines, ["a", "c", "d"])
        XCTAssertTrue(watch.settle { _ in true })
        XCTAssertEqual(watch.baseline, ["a", "c", "d"])
        XCTAssertTrue(watch.absorbRemovals(["a", "d"], at: t + 240), "the next poll takes the removal")
        XCTAssertEqual(watch.baseline, ["a", "d"]); XCTAssertEqual(watch.status, .unchanged)
    }

    /// #287: an issue watch has no quiet period, and a change seen while a wake-up waits asks for another.
    func testObserveAtOnceWakesOnTheFirstPollAndDoesntHoldLaterChanges() {
        let t = Date()
        var watch = LineWatch(armedAt: t)
        XCTAssertNil(watch.observeAtOnce(["r", "a"], at: t), "the first poll is the baseline")
        XCTAssertNil(watch.observeAtOnce(["r", "a"], at: t + 60))
        XCTAssertNil(watch.observeAtOnce(["r", "a", "b"], at: t + 60, startedAt: t - 1), "a poll from before the watch was armed")
        XCTAssertEqual(watch.observeAtOnce(["r", "a", "b"], at: t + 120), ["r", "a", "b"], "the first poll that sees it")
        watch.woke(eventID: "e1", lines: ["r", "a", "b"], at: t + 120)
        XCTAssertNil(watch.observeAtOnce(["r", "a", "b"], at: t + 180), "already asked about")
        XCTAssertEqual(watch.observeAtOnce(["r", "a", "b", "c"], at: t + 240), ["r", "a", "b", "c"], "not held while e1 waits")
        watch.woke(eventID: "e2", lines: ["r", "a", "b", "c"], at: t + 240)
        XCTAssertEqual(watch.baseline, ["r", "a"])
        XCTAssertFalse(watch.settle { $0 == "e1" }, "only the newest wake-up's delivery moves the baseline")
        XCTAssertTrue(watch.settle { $0 == "e2" })
        XCTAssertEqual(watch.baseline, ["r", "a", "b", "c"]); XCTAssertNil(watch.wake); XCTAssertEqual(watch.status, .unchanged)
        for n in 1...5 { XCTAssertNil(watch.observeAtOnce(["r", "a", "b", "c"], at: t + 240 + Double(n) * 60), "never asked again") }
        // A change back to the baseline while a wake-up waits asks for nothing; the waiting one still goes.
        XCTAssertNotNil(watch.observeAtOnce(["r", "a", "b", "c", "d"], at: t + 900))
        watch.woke(eventID: "e3", lines: ["r", "a", "b", "c", "d"], at: t + 900)
        XCTAssertNil(watch.observeAtOnce(["r", "a", "b", "c"], at: t + 960))
        XCTAssertEqual(watch.wake?.eventID, "e3")
    }

    /// The fixed query, every page followed, names only as variables.
    func testFetchFollowsPagesAndPassesNamesAsVariables() throws {
        var calls: [[String]] = []
        let pages: [Object] = [
            ["data": ["repository": ["issues": ["pageInfo": ["hasNextPage": true, "endCursor": "c1"],
                                                "nodes": [["number": 1, "author": ["login": "me"], "labels": ["nodes": [["name": "bug"]]],
                                                           "comments": ["nodes": [["databaseId": 11, "author": ["login": "me"]], ["databaseId": 12, "author": NSNull()]]]]]]]]],
            ["data": ["repository": ["issues": ["pageInfo": ["hasNextPage": false, "endCursor": NSNull()],
                                                "nodes": [["number": 2, "author": NSNull(), "labels": ["nodes": []], "comments": ["nodes": []]]]]]]],
        ]
        let s = try IssueQuery.fetch(repo) { args in
            calls.append(args)
            return try JSONSerialization.data(withJSONObject: pages[calls.count - 1])
        }
        XCTAssertEqual(s.issues.map(\.number), [1, 2])
        XCTAssertEqual(s.issues[0].labels, ["bug"]); XCTAssertEqual(s.issues[0].comments, [.init(id: 11, author: "me"), .init(id: 12, author: nil)])
        XCTAssertNil(s.issues[1].author)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(Array(calls[0].prefix(4)), ["api", "graphql", "--hostname", "github.com"])
        XCTAssertTrue(calls[0].contains("owner=o") && calls[0].contains("name=r")); XCTAssertTrue(calls[1].contains("after=c1"))
        XCTAssertTrue(calls[0][5].hasPrefix("query=") && !calls[0][5].contains("\"o\""), "names never go into the query text")
        XCTAssertThrowsError(try IssueQuery.fetch(repo) { _ in Data(#"{"data":{"repository":null}}"#.utf8) })
        XCTAssertThrowsError(try IssueQuery.fetch(repo) { _ in Data(#"{"errors":[{"message":"Bad credentials"}]}"#.utf8) }) {
            XCTAssertTrue($0.localizedDescription.contains("Bad credentials"))
        }
    }

    // MARK: In a goal

    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-issue-watch-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"
        var goal = Goal(managerID: owner.id, title: "Address ymux issues")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"; goal.background = true
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        c.state.sessions = [owner]; c.state.goals = [goal]
        c.ghExecutable = "/nonexistent/gh"
        return (c, root, goal.id, owner.id)
    }
    func later(_ seconds: TimeInterval = 7 * 86400) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds)) }
    @MainActor func update(_ c: Coordinator, _ goalID: String, _ owner: String, _ checks: [Object]) throws -> Goal {
        try c.updateGoal(managerID: owner, args: ["goal_id": goalID, "expected_revision": c.state.goals!.first { $0.id == goalID }!.revision,
                                                  "work_state": "external", "external_checks": checks], automaticOwner: true)
    }
    let check: Object = ["condition": "New ymux issues", "check_method": "gh issue list", "issue_watch": ["repo": "o/r"]]

    @MainActor func testAnIssueByTheUserWakesTheLeadAndClosingOneDoesNot() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var withTime = check; withTime["next_check_at"] = later()
        var goal = try update(c, id, owner, [withTime])
        let watch = try XCTUnwrap(goal.checks[0].issueWatch)
        XCTAssertNil(goal.checks[0].prWatch)
        let shown = c.checkInfo(goal.checks[0])
        XCTAssertNil(shown["issue_watch"])
        let info = try XCTUnwrap(shown["trigger"] as? Object)
        XCTAssertEqual(info["default_authors"] as? String, "your gh login")
        XCTAssertEqual(object(info["args"])["authors"] as? [String], [])
        XCTAssertEqual(object(info["args"])["repo"] as? String, "https://github.com/o/r")
        c.projection.applyIfStale()
        XCTAssertTrue(c.projection.inBackground(id), "a background goal waiting on its watch is in Background")

        let t = Date(), key = watch.key
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(1, "me", [], [])])), login: "me", startedAt: t, now: t)
        XCTAssertEqual(c.state.goals![0].checks[0].issueWatch?.watch.baseline, ["repo github.com/o/r", "issue #1 open by me"])
        let generation = c.state.goals![0].reviewGeneration
        // Someone else's issue never wakes the lead.
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(1, "me", [], []), (2, "mallory", [], [])])), login: "me", startedAt: t + 600, now: t + 600)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation); XCTAssertEqual(c.state.goals![0].checks[0].issueWatch?.watch.status, .unchanged)
        // The user's new issue does, on the first poll that sees it (#287).
        let opened = snapshot([(1, "me", [], []), (2, "mallory", [], []), (3, "me", [], [])])
        c.applyIssuePoll(key, repo: repo, result: .success(opened), login: "me", startedAt: t + 700, now: t + 700)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        c.applyIssuePoll(key, repo: repo, result: .success(opened), login: "me", startedAt: t + 760, now: t + 760)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1, "the same lines don't wake it again")
        let event = try XCTUnwrap(c.state.goals![0].reviewEvents?.last)
        XCTAssertTrue(event.reason.hasPrefix("A watched repository's issues changed: New ymux issues\nrepo: https://github.com/o/r"), event.reason)
        XCTAssertTrue(event.reason.contains("\n+ issue #3 open by me\n"), event.reason)
        XCTAssertFalse(event.reason.contains("mallory"))
        XCTAssertTrue(Coordinator.carriesWatchWake(event.reason), "the review prompt carries it, as a PR watch's")

        // The lead handles it (an update consumes the event), then closes both issues: no new wake-up.
        goal = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Fixed #3"], automaticOwner: true)
        c.settlePullRequestWatches()
        XCTAssertNil(c.state.goals![0].checks[0].issueWatch?.watch.wake)
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(2, "mallory", [], [])])), login: "me", startedAt: t + 2000, now: t + 2000)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        XCTAssertEqual(c.state.goals![0].checks[0].issueWatch?.watch.baseline, ["repo github.com/o/r"])
        XCTAssertEqual(c.state.goals![0].checks[0].issueWatch?.watch.status, .unchanged)

        // A new issue and the user's answer on it wake the lead too.
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(4, "me", [], [])])), login: "me", startedAt: t + 3000, now: t + 3000)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 2)
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Asked on #4"], automaticOwner: true)
        c.settlePullRequestWatches()
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(4, "me", [], [(77, "me")])])), login: "me", startedAt: t + 4000, now: t + 4000)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 3)
        XCTAssertTrue(c.state.goals![0].reviewEvents!.last!.reason.contains("+ issue #4 comment 77 by me"))
        XCTAssertEqual(c.state.goals![0].status, "active", "the watch keeps the goal open")
    }

    /// #287: while the lead is in a turn, a later change isn't held until the first wake-up is
    /// consumed. An unsent wake-up is replaced by one listing everything since the baseline, which
    /// releases the lead's inbox wait again; one already sent stays and the new one follows it.
    @MainActor func testChangesDuringATurnReachTheLeadWithoutWaitingForTheFirstWake() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var withTime = check; withTime["next_check_at"] = later()
        _ = try update(c, id, owner, [withTime])
        c.state.sessions[0].activeTurn = "turn-1"; c.state.sessions[0].activity = "Running"
        let key = c.state.goals![0].checks[0].issueWatch!.key, t = Date()
        let watch = { c.state.goals![0].checks[0].issueWatch!.watch }
        let pending = { (c.state.goals![0].reviewEvents ?? []).filter { $0.delivery == "pending" && Coordinator.carriesWatchWake($0.reason) } }
        func poll(_ issues: [(Int, String, [String], [(Int, String)])], _ at: TimeInterval) {
            c.applyIssuePoll(key, repo: repo, result: .success(snapshot(issues)), login: "me", startedAt: t + at, now: t + at)
        }
        poll([(1, "me", [], [])], 0)
        let generation = c.state.goals![0].reviewGeneration
        c.noteGoalEventsShown(owner)
        XCTAssertFalse(c.hasUnshownGoalEvents(owner))

        // #3 opens: the first poll that sees it queues the wake-up, and a waiting lead's inbox wait returns.
        poll([(1, "me", [], []), (3, "me", [], [])], 60)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        let first = try XCTUnwrap(pending().last)
        XCTAssertTrue(first.reason.contains("\n+ issue #3 open by me\n"), first.reason)
        XCTAssertTrue(c.hasUnshownGoalEvents(owner))
        c.noteGoalEventsShown(owner)

        // A comment on #3 and a new #4 come while that wake-up waits: they replace it at once.
        poll([(1, "me", [], []), (3, "me", [], [(31, "me")]), (4, "me", [], [])], 120)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 2)
        XCTAssertEqual(pending().count, 1, "one wake-up, with everything since the baseline")
        let second = try XCTUnwrap(pending().first)
        XCTAssertNotEqual(second.id, first.id); XCTAssertFalse((c.state.goals![0].reviewEvents ?? []).contains { $0.id == first.id })
        for line in ["+ issue #3 open by me", "+ issue #3 comment 31 by me", "+ issue #4 open by me"] { XCTAssertTrue(second.reason.contains(line), second.reason) }
        XCTAssertEqual(watch().wake?.eventID, second.id)
        XCTAssertTrue(c.hasUnshownGoalEvents(owner), "a lead that went back to waiting is woken again")

        // That wake-up is on its way to the lead (sent, outcome not known yet). A new #5 doesn't wait for it.
        let s = c.state.goals![0].reviewEvents!.firstIndex { $0.id == second.id }!
        c.state.goals?[0].reviewEvents?[s].delivery = "sending"; c.state.goals?[0].reviewState = "sending"
        poll([(1, "me", [], []), (3, "me", [], [(31, "me")]), (4, "me", [], []), (5, "me", [], [])], 180)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 3)
        XCTAssertTrue(c.state.goals![0].reviewEvents!.contains { $0.id == second.id }, "a sent wake-up stays")
        let third = try XCTUnwrap(pending().last)
        XCTAssertTrue(third.reason.contains("+ issue #5 open by me"), third.reason)
        XCTAssertTrue(third.reason.contains("+ issue #4 open by me"), "not lost if the earlier one never arrived")
        XCTAssertEqual(watch().wake?.eventID, third.id)
        XCTAssertEqual(watch().baseline, ["repo github.com/o/r", "issue #1 open by me"], "nothing confirmed yet")

        // The same lines, many times: no more wake-ups.
        for n in 1...10 { poll([(1, "me", [], []), (3, "me", [], [(31, "me")]), (4, "me", [], []), (5, "me", [], [])], 180 + Double(n) * 60) }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 3)

        // The sent one arrived; the lead then handles the rest (an update consumes it).
        c.state.goals?[0].reviewEvents?[s].delivery = "delivered"; c.state.goals?[0].reviewState = "pending"
        c.settlePullRequestWatches()
        XCTAssertEqual(watch().wake?.eventID, third.id, "the newest wake-up still waits")
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Working on #3-#5"], automaticOwner: true)
        c.settlePullRequestWatches()
        XCTAssertNil(watch().wake); XCTAssertEqual(watch().status, .unchanged)
        XCTAssertEqual(watch().baseline?.count, 6)
        let settled = c.state.goals![0].reviewGeneration
        for n in 1...5 { poll([(1, "me", [], []), (3, "me", [], [(31, "me")]), (4, "me", [], []), (5, "me", [], [])], 2000 + Double(n) * 60) }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, settled, "never delivered again")
        // Closing issues still doesn't wake it.
        poll([(4, "me", [], [])], 3000)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, settled)
        XCTAssertEqual(watch().baseline, ["repo github.com/o/r", "issue #4 open by me"])
    }

    /// #287: a wake-up delivered in a turn moves the baseline before the next poll compares, so
    /// the next wake-up lists only what's new, without waiting for the maintenance tick.
    @MainActor func testAPollAfterDeliveryWakesWithOnlyWhatIsNew() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var withTime = check; withTime["next_check_at"] = later()
        _ = try update(c, id, owner, [withTime])
        let key = c.state.goals![0].checks[0].issueWatch!.key, t = Date()
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([])), login: "me", startedAt: t, now: t)
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(3, "me", [], [])])), login: "me", startedAt: t + 60, now: t + 60)
        let first = try XCTUnwrap(c.state.goals![0].reviewEvents?.last)
        // Started a turn that carries it.
        let k = c.state.goals![0].reviewEvents!.firstIndex { $0.id == first.id }!
        c.state.goals?[0].reviewEvents?[k].delivery = "delivered"; c.state.goals?[0].reviewEvents?[k].turnID = "turn-2"
        c.state.goals?[0].reviewState = "none"
        c.state.sessions[0].activeTurn = "turn-2"; c.state.sessions[0].activity = "Running"
        c.applyIssuePoll(key, repo: repo, result: .success(snapshot([(3, "me", [], []), (6, "me", [], [])])), login: "me", startedAt: t + 120, now: t + 120)
        let next = try XCTUnwrap(c.state.goals![0].reviewEvents?.last)
        XCTAssertNotEqual(next.id, first.id)
        XCTAssertTrue(next.reason.contains("+ issue #6 open by me"), next.reason)
        XCTAssertFalse(next.reason.contains("issue #3"), next.reason)
        XCTAssertEqual(next.delivery, "pending"); XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.goals![0].reviewEvents![k].delivery, "delivered", "the turn's own wake-up is untouched")
        _ = owner
    }

    @MainActor func testWatchCheckRulesAndFailures() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var withTime = check; withTime["next_check_at"] = later()
        let goal = try update(c, id, owner, [withTime])
        let checkID = goal.checks[0].id
        // The same repo without an id keeps the check and its baseline; changed filters need rearm.
        c.applyIssuePoll(goal.checks[0].issueWatch!.key, repo: repo, result: .success(snapshot([])), login: "me", startedAt: Date(), now: Date())
        let kept = try update(c, id, owner, [withTime])
        XCTAssertEqual(kept.checks[0].id, checkID); XCTAssertNotNil(kept.checks[0].issueWatch?.watch.baseline)
        var filtered = withTime; filtered["issue_watch"] = ["repo": "o/r", "labels": ["bug"]]
        XCTAssertThrowsError(try update(c, id, owner, [filtered])) { XCTAssertTrue($0.localizedDescription.contains("rearm"), $0.localizedDescription) }
        filtered["rearm"] = true
        XCTAssertNil(try update(c, id, owner, [filtered]).checks[0].issueWatch?.watch.baseline)
        var both = withTime; both["pr_watch"] = ["url": "https://github.com/o/r/pull/1"]
        XCTAssertThrowsError(try update(c, id, owner, [both]))
        // Three failed polls in a row wake the lead once.
        let key = c.state.goals![0].checks[0].issueWatch!.key, generation = c.state.goals![0].reviewGeneration
        for n in 0..<5 { c.applyIssuePoll(key, repo: repo, result: .failure(YmuxError.message("gh: HTTP 502")), login: nil, startedAt: Date() + Double(n), now: Date() + Double(n)) }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        XCTAssertTrue(c.state.goals![0].reviewEvents!.last!.reason.hasPrefix("A watched repository's issues can't be polled"))
    }

    /// A fake gh script: one poll per repository, the login read once, and "Poll now".
    @MainActor func testTheTickPollsWithAFakeGH() async throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("gh"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page: Object = ["data": ["repository": ["issues": ["pageInfo": ["hasNextPage": false], "nodes": [
            ["number": 279, "author": ["login": "me"], "labels": ["nodes": []], "comments": ["nodes": [["databaseId": 5, "author": ["login": "me"]]]]],
            ["number": 280, "author": ["login": "stranger"], "labels": ["nodes": []], "comments": ["nodes": []]],
        ]]]]]
        try JSONSerialization.data(withJSONObject: page).write(to: folder.appendingPathComponent("issues.json"))
        let gh = folder.appendingPathComponent("gh")
        try """
        #!/bin/sh
        dir="$(dirname "$0")"
        printf '%s %s\\n' "$1" "$2" >> "$dir/calls.log"
        case "$*" in
          "api user --hostname github.com --jq .login") echo me ;;
          *"api graphql --hostname github.com -f query="*"issues(states: OPEN"*) cat "$dir/issues.json" ;;
          *) echo "unexpected" >&2; exit 1 ;;
        esac
        """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        c.ghExecutable = gh.path
        var a = check; a["next_check_at"] = later()
        var b: Object = ["condition": "Bugs", "check_method": "gh", "next_check_at": later(), "issue_watch": ["repo": "https://github.com/o/r", "authors": ["stranger"], "comments": false, "every_seconds": 60]]
        _ = try update(c, id, owner, [a, b])
        c.issueWatchTick(); c.issueWatchTick()
        for _ in 0..<1000 where !c.pullRequestPollsRunning.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let checks = c.state.goals![0].checks
        XCTAssertEqual(checks[0].issueWatch?.watch.baseline, ["repo github.com/o/r", "issue #279 open by me", "issue #279 comment 5 by me"])
        XCTAssertEqual(checks[1].issueWatch?.watch.baseline, ["repo github.com/o/r", "issue #280 open by stranger"])
        var calls = try String(contentsOf: folder.appendingPathComponent("calls.log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.filter { $0.contains("graphql") }.count, 1, "one poll for both checks")
        XCTAssertEqual(calls.filter { $0.contains("api user") }.count, 1)
        c.issueWatchTick()
        XCTAssertTrue(c.pullRequestPollsRunning.isEmpty, "not due again yet")
        c.pollPullRequestWatchNow(goalID: id, checkID: checks[0].id)
        XCTAssertTrue(c.pullRequestPollIsRunning(checks[0]))
        for _ in 0..<1000 where !c.pullRequestPollsRunning.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        calls = try String(contentsOf: folder.appendingPathComponent("calls.log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.filter { $0.contains("graphql") }.count, 2)
        // A snoozed goal's watch doesn't poll.
        try c.setGoalStatus(id, status: "snoozed", until: Date().addingTimeInterval(3600))
        c.pullRequestPolls = [:]
        c.issueWatchTick()
        XCTAssertTrue(c.pullRequestPollsRunning.isEmpty)
        b = [:]; _ = b
    }

    @MainActor func testTheWatchSurvivesARestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-issue-watch-restart-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("data")
        let id = try { () throws -> String in
            let c = try Coordinator(directory: dir)
            var owner = Session(projectID: "p", title: "Owner", workspace: root.path, manager: true); owner.threadID = "t"
            c.state.sessions = [owner]
            let goal = try c.updateGoal(managerID: owner.id, args: ["title": "Listener", "background": true, "work_state": "external",
                                                                  "external_checks": [["condition": "Issues", "check_method": "gh", "next_check_at": later(), "issue_watch": ["repo": "o/r"]]]])
            c.applyIssuePoll(goal.checks[0].issueWatch!.key, repo: repo, result: .success(snapshot([(1, "me", [], [])])), login: "me", startedAt: Date(), now: Date())
            try c.persist("test")
            return goal.id
        }()
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.goals?.first { $0.id == id }?.checks.first?.issueWatch?.watch.baseline, ["repo github.com/o/r", "issue #1 open by me"])
    }
}
