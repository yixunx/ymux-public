import XCTest
@testable import YmuxCore

/// #257 inside a goal: the lead's external_checks input, shared polls, wake-ups
/// as goal review events, baselines that move on confirmed delivery, and `gh`
/// started with a fixed environment (a fake script, never the network).
final class PullRequestWatchGoalTests: XCTestCase {
    let url = "https://github.com/o/r/pull/7"
    let pr = PullRequest(URL(string: "https://github.com/o/r/pull/7")!)!

    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-pr-watch-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"
        var goal = Goal(managerID: owner.id, title: "Wait for review")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        c.state.sessions = [owner]; c.state.goals = [goal]
        // Fail loudly rather than ever reaching a real gh.
        c.ghExecutable = "/nonexistent/gh"
        return (c, root, goal.id, owner.id)
    }
    func later(_ seconds: TimeInterval = 3600) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds)) }
    @MainActor func update(_ c: Coordinator, _ goalID: String, _ owner: String, _ checks: [Object], workState: String = "external") throws -> Goal {
        try c.updateGoal(managerID: owner, args: ["goal_id": goalID, "expected_revision": c.state.goals!.first { $0.id == goalID }!.revision,
                                                  "work_state": workState, "external_checks": checks], automaticOwner: true)
    }
    func snapshot(reviews: [(Int, String, String)] = [], decision: String? = nil) -> PullRequestSnapshot {
        var s = PullRequestSnapshot(); s.state = "OPEN"; s.reviewDecision = decision
        s.reviews = reviews.map { .init(id: $0.0, author: .init(login: $0.1, bot: false), state: $0.2, url: "https://github.com/o/r/pull/7#pullrequestreview-\($0.0)") }
        return s
    }

    @MainActor func testAnOrdinaryUpdateKeepsTheCheckAndItsBaselineAndFilterChangesNeedRearm() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var goal = try update(c, id, owner, [["condition": "Reviewer answers", "check_method": "Read the PR", "next_check_at": later(), "pr_watch": ["url": url]]])
        let checkID = goal.checks[0].id
        XCTAssertEqual(goal.checks[0].prWatch?.wakeOn, PullRequestWatch.defaultKinds)
        let start = Date()
        c.applyPullRequestPoll(goal.checks[0].prWatch!.key, pr: pr, result: .success(snapshot()), login: "me", startedAt: start, now: start)
        XCTAssertEqual(c.state.goals![0].checks[0].prWatch?.watch.baseline?.first, "pr github.com/o/r#7")
        // The lead's update result shows the id to pass back.
        let checks: [Object] = [["id": checkID, "condition": "Reviewer answers", "check_method": "Read the PR",
                                 "next_check_at": later(), "pr_watch": ["url": url]]]
        let info = object(try c.goalTool("ymux_update_goal", managerID: owner, args: [
            "goal_id": id, "expected_revision": c.state.goals![0].revision, "external_checks": checks
        ]))
        let shown = try XCTUnwrap((info["external_checks"] as? [Object])?.first)
        XCTAssertEqual(shown["id"] as? String, checkID)
        XCTAssertEqual((shown["trigger"] as? Object)?["status"] as? String, "unchanged")
        // A new time, by id, keeps the baseline; so does the same url without an id.
        goal = try update(c, id, owner, [["id": checkID, "condition": "Reviewer answers", "check_method": "Read the PR", "next_check_at": later(7200), "pr_watch": ["url": url, "every_seconds": 300]]])
        XCTAssertEqual(goal.checks[0].id, checkID); XCTAssertNotNil(goal.checks[0].prWatch?.watch.baseline); XCTAssertEqual(goal.checks[0].prWatch?.everySeconds, 300)
        goal = try update(c, id, owner, [["condition": "Reviewer answers", "check_method": "Read the PR", "next_check_at": later(), "pr_watch": ["url": url]]])
        XCTAssertEqual(goal.checks[0].id, checkID); XCTAssertNotNil(goal.checks[0].prWatch?.watch.baseline)
        // Changing the filters without rearm is refused; with rearm, the next poll takes a new baseline.
        XCTAssertThrowsError(try update(c, id, owner, [["id": checkID, "condition": "Reviewer answers", "check_method": "Read the PR", "next_check_at": later(), "pr_watch": ["url": url, "ignore_bots": true]]])) {
            XCTAssertTrue($0.localizedDescription.contains("rearm"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try update(c, id, owner, [["id": checkID, "condition": "Other", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": "https://github.com/o/r/pull/8"]]]))
        goal = try update(c, id, owner, [["id": checkID, "condition": "Reviewer answers", "check_method": "Read the PR", "next_check_at": later(), "rearm": true, "pr_watch": ["url": url, "ignore_bots": true]]])
        XCTAssertEqual(goal.checks[0].id, checkID); XCTAssertNil(goal.checks[0].prWatch?.watch.baseline); XCTAssertTrue(goal.checks[0].prWatch!.ignoreBots)
        XCTAssertThrowsError(try update(c, id, owner, [["id": "nope", "condition": "x", "check_method": "y", "next_check_at": later()]]))
        XCTAssertThrowsError(try update(c, id, owner, [["condition": "x", "check_method": "y", "next_check_at": later(), "pr_watch": ["url": "gh pr view 7"]]]))
        // The schema offers exactly the new fields.
        let tool = try XCTUnwrap(Coordinator.goalTools.first { $0["name"] as? String == "ymux_update_goal" })
        let check = try XCTUnwrap(((object(tool["inputSchema"])["properties"] as? Object)?["external_checks"] as? Object)?["items"] as? Object)
        XCTAssertEqual(Set((check["properties"] as? Object ?? [:]).keys), ["id", "condition", "check_method", "next_check_at", "trigger", "pr_watch", "issue_watch", "rearm"])
        let prProperties = object(object(object(check["properties"])["pr_watch"])["properties"])
        XCTAssertEqual(object(prProperties["ignore_checks"])["type"] as? String, "array")
        XCTAssertTrue(BuiltinTriggers.pullRequest.manifest.params.contains { $0.name == "ignore_checks" && $0.type == "string_list" })
    }

    @MainActor func testReadGoalListsPendingChecksWithoutChangingAnExistingBaseline() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goal = try update(c, id, owner, [
            ["condition": "All checks", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": url, "wake_on": ["ci"]]],
        ])
        let t = Date()
        // Simulate a watch whose baseline predates check-context support.
        let key = try XCTUnwrap(goal.checks[0].prWatch?.key)
        let legacy = PullRequestWatchTests.FakeGraphQL()
        legacy.responses["main"] = PullRequestWatchTests.wrap(["commits": ["nodes": [
            PullRequestWatchTests.commit("head", name: "Alice", login: "alice", ci: "PENDING"),
        ]]])
        let oldSnapshot = try PullRequestQuery.fetch(pr, run: legacy.run)
        c.applyPullRequestPoll(key, pr: pr, result: .success(oldSnapshot), login: "me", startedAt: t, now: t)
        let baseline = c.state.goals![0].checks[0].prWatch?.watch.baseline
        let fake = PullRequestWatchTests.FakeGraphQL()
        fake.responses["main"] = PullRequestWatchTests.ciResponse(
            (0..<12).map { PullRequestWatchTests.statusContext("check-\($0)", "PENDING") }
        )
        let newSnapshot = try PullRequestQuery.fetch(pr, includeCheckContexts: true, run: fake.run)
        c.applyPullRequestPoll(key, pr: pr, result: .success(newSnapshot), login: "me", startedAt: t + 120, now: t + 120)
        let info = try XCTUnwrap(c.goalTool("ymux_read_goal", managerID: owner, args: ["goal_id": id]) as? Object)
        let check = try XCTUnwrap((info["external_checks"] as? [Object])?.first)
        XCTAssertNil(check["pr_watch"])
        let watch = try XCTUnwrap(check["trigger"] as? Object)
        let expected = Array((0..<12).map { "check-\($0)" }.sorted().prefix(10))
        XCTAssertEqual(watch["pending_checks"] as? [String], expected)
        XCTAssertEqual(watch["status"] as? String, "unchanged")
        XCTAssertEqual(c.state.goals![0].checks[0].prWatch?.watch.baseline, baseline)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, goal.reviewGeneration)
        // A shared poll started while the CI watch was inactive has no contexts for it.
        c.applyPullRequestPoll(key, pr: pr, result: .success(oldSnapshot), login: "me", startedAt: t + 240, now: t + 240,
                               includeCheckContexts: false)
        XCTAssertEqual(c.state.goals![0].checks[0].prWatch?.pendingChecks, expected)
        XCTAssertEqual(c.state.goals![0].checks[0].prWatch?.watch.lastPollAt, t + 120)
    }

    @MainActor func testCIPassWakesOnlyTheFilteredWatchAndReadGoalShowsPendingChecks() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let ignored = ["docs/changelog", "policy-bot*"]
        let allArgs: Object = ["url": url, "wake_on": ["ci"]]
        var filteredArgs = allArgs
        filteredArgs["ignore_checks"] = ignored
        _ = try update(c, id, owner, [
            ["condition": "All checks", "check_method": "Read", "next_check_at": later(), "pr_watch": allArgs],
            ["condition": "CI only", "check_method": "Read", "next_check_at": later(),
             "trigger": ["name": "github.pr", "args": filteredArgs]],
        ])
        let key = c.state.goals![0].checks[0].prWatch!.key
        let t = Date()
        func poll(_ contexts: [Object], at time: Date) throws {
            let fake = PullRequestWatchTests.FakeGraphQL()
            fake.responses["main"] = PullRequestWatchTests.ciResponse(contexts)
            let snapshot = try PullRequestQuery.fetch(pr, includeCheckContexts: true, run: fake.run)
            c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot), login: "me", startedAt: time, now: time)
        }
        let manual = [
            PullRequestWatchTests.statusContext("docs/changelog", "PENDING"),
            PullRequestWatchTests.statusContext("policy-bot: develop", "PENDING"),
        ]
        let neutral = [
            PullRequestWatchTests.checkRun("CodeQL analysis", conclusion: "NEUTRAL"),
            PullRequestWatchTests.checkRun("CodeQL results", conclusion: "NEUTRAL"),
        ]
        let generation = c.state.goals![0].reviewGeneration
        let test = PullRequestWatchTests.statusContext("CircleCI/test", "PENDING")
        let build = PullRequestWatchTests.checkRun("CircleCI/build", status: "IN_PROGRESS")
        try poll(manual + neutral + [test, build], at: t)
        func watchInfo(_ index: Int) throws -> Object {
            let info = try XCTUnwrap(c.goalTool("ymux_read_goal", managerID: owner, args: ["goal_id": id]) as? Object)
            let checks = try XCTUnwrap(info["external_checks"] as? [Object])
            return try XCTUnwrap(checks[index]["trigger"] as? Object)
        }
        XCTAssertEqual(try watchInfo(0)["pending_checks"] as? [String], ["CircleCI/build", "CircleCI/test", "docs/changelog", "policy-bot: develop"])
        XCTAssertEqual(try watchInfo(1)["pending_checks"] as? [String], ["CircleCI/build", "CircleCI/test"])
        XCTAssertEqual(object(try watchInfo(1)["args"])["ignore_checks"] as? [String], ignored)
        let built = manual + neutral + [PullRequestWatchTests.checkRun("CircleCI/build", conclusion: "SUCCESS")]
        try poll(built + [test], at: t + LineWatch.quietPeriod)
        XCTAssertEqual(try watchInfo(1)["pending_checks"] as? [String], ["CircleCI/test"])
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        let passed = built + [PullRequestWatchTests.statusContext("CircleCI/test", "SUCCESS")]
        let finished = t + 2 * LineWatch.quietPeriod
        try poll(passed, at: finished)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation)
        XCTAssertEqual(try watchInfo(0)["pending_checks"] as? [String], ["docs/changelog", "policy-bot: develop"])
        XCTAssertTrue((try watchInfo(0)["ci_note"] as? String)?.contains("ignore_checks") == true)
        XCTAssertNil(try watchInfo(1)["pending_checks"])
        try poll(passed, at: finished + LineWatch.quietPeriod)
        let goal = c.state.goals![0]
        XCTAssertEqual(goal.reviewGeneration, generation + 1)
        XCTAssertTrue(goal.reviewEvents?.last?.reason.contains("CI only\npr:") == true)
        XCTAssertTrue(goal.reviewEvents?.last?.reason.contains("- ci pending\n+ ci success") == true)
        XCTAssertEqual(goal.checks[0].prWatch?.watch.baseline?.last, "ci pending")
        XCTAssertNil(goal.checks[0].prWatch?.watch.wake)
    }

    @MainActor func testChangingIgnoredChecksRequiresRearmAndRejectsAnOlderPoll() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var args: Object = ["url": url, "wake_on": ["ci"]]
        var check: Object = ["condition": "CI", "check_method": "Read", "next_check_at": later(), "pr_watch": args]
        let goal = try update(c, id, owner, [check])
        let key = try XCTUnwrap(goal.checks[0].prWatch?.key)
        let fake = PullRequestWatchTests.FakeGraphQL()
        fake.responses["main"] = PullRequestWatchTests.ciResponse([PullRequestWatchTests.statusContext("docs/changelog", "PENDING")])
        let snapshot = try PullRequestQuery.fetch(pr, includeCheckContexts: true, run: fake.run)
        let t = Date()
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot), login: "me", startedAt: t, now: t)
        check["id"] = goal.checks[0].id
        let same = try update(c, id, owner, [check])
        XCTAssertEqual(same.checks[0].prWatch?.pendingChecks, ["docs/changelog"])
        XCTAssertEqual(same.checks[0].prWatch?.watch.baseline?.last, "ci pending")

        args["ignore_checks"] = ["docs/changelog"]
        check["pr_watch"] = args
        XCTAssertThrowsError(try update(c, id, owner, [check])) {
            XCTAssertTrue($0.localizedDescription.contains("rearm"))
        }
        check["rearm"] = true
        let rearmed = try update(c, id, owner, [check])
        XCTAssertEqual(rearmed.checks[0].id, goal.checks[0].id)
        XCTAssertNil(rearmed.checks[0].prWatch?.pendingChecks)
        XCTAssertNil(rearmed.checks[0].prWatch?.watch.baseline)
        let newPoll = Date() + 1
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot), login: "me", startedAt: t, now: newPoll)
        XCTAssertNil(c.state.goals![0].checks[0].prWatch?.watch.baseline)
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot), login: "me", startedAt: newPoll, now: newPoll)
        let saved = try XCTUnwrap(c.state.goals![0].checks.first)
        XCTAssertEqual(saved.prWatch?.watch.baseline?.last, "ci success")
        XCTAssertEqual(saved.trigger?.args["ignore_checks"], .strings(["docs/changelog"]))
        XCTAssertNil(saved.prWatch?.watch.wake)
        XCTAssertEqual(try JSONDecoder().decode(GoalCheck.self, from: JSONEncoder().encode(saved)).prWatch, saved.prWatch)
    }

    @MainActor func testAChangeWakesTheLeadOnceAndTheBaselineMovesOnDelivery() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        // Waiting on the user doesn't hold a PR change back.
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "work_state": "human", "human_actions": ["Review the plan"],
                                                      "external_checks": [["condition": "Reviewer answers", "check_method": "Read the PR", "next_check_at": later(), "pr_watch": ["url": url]]]], automaticOwner: true)
        let key = c.state.goals![0].checks[0].prWatch!.key
        let t = Date()
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot(decision: nil)), login: "me", startedAt: t, now: t)
        let generation = c.state.goals![0].reviewGeneration
        let changed = snapshot(reviews: [(30, "bob", "CHANGES_REQUESTED"), (31, "me", "COMMENTED")], decision: "CHANGES_REQUESTED")
        c.applyPullRequestPoll(key, pr: pr, result: .success(changed), login: "me", startedAt: t + 120, now: t + 120)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation, "The quiet period hasn't passed")
        c.applyPullRequestPoll(key, pr: pr, result: .success(changed), login: "me", startedAt: t + 120 + LineWatch.quietPeriod, now: t + 120 + LineWatch.quietPeriod)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        let event = try XCTUnwrap(c.state.goals![0].reviewEvents?.last)
        XCTAssertTrue(event.reason.hasPrefix("A watched PR changed: Reviewer answers\npr: https://github.com/o/r/pull/7"), event.reason)
        XCTAssertTrue(event.reason.contains("- review_decision NONE\n+ review_decision CHANGES_REQUESTED\n+ review 30 bob CHANGES_REQUESTED"), event.reason)
        XCTAssertFalse(event.reason.contains("review 31"), "The user's own review is ignored")
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        let watch = { c.state.goals![0].checks[0].prWatch!.watch }
        XCTAssertEqual(watch().wake?.eventID, event.id)
        // Not delivered yet (or sent with an unknown outcome, #406): the same event stands, and more changes don't add events.
        c.state.goals?[0].reviewEvents?[c.state.goals![0].reviewEvents!.count - 1].uncertainSends = 1
        let more = snapshot(reviews: [(30, "bob", "CHANGES_REQUESTED"), (40, "carol", "APPROVED")], decision: "CHANGES_REQUESTED")
        for n in 1...10 { c.applyPullRequestPoll(key, pr: pr, result: .success(more), login: "me", startedAt: t + 2000 + Double(n) * 120, now: t + 2000 + Double(n) * 120) }
        c.settlePullRequestWatches()
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1)
        XCTAssertFalse(watch().baseline!.contains { $0.hasPrefix("review 30") })
        // Delivered: the baseline is the event's lines, and the later review is the next event.
        c.state.goals?[0].reviewEvents?[c.state.goals![0].reviewEvents!.count - 1].delivery = "delivered"; c.state.goals?[0].reviewState = "none"
        c.settlePullRequestWatches()
        XCTAssertTrue(watch().baseline!.contains { $0.hasPrefix("review 30") }); XCTAssertFalse(watch().baseline!.contains { $0.hasPrefix("review 40") })
        c.applyPullRequestPoll(key, pr: pr, result: .success(more), login: "me", startedAt: t + 4000, now: t + 4000)
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 2)
        XCTAssertTrue(c.state.goals![0].reviewEvents!.last!.reason.contains("+ review 40 carol APPROVED"))
        XCTAssertFalse(c.state.goals![0].reviewEvents!.last!.reason.contains("review 30"))
        // An update at the revision that showed it consumes the event, which also moves the baseline.
        _ = try c.updateGoal(managerID: owner, args: ["goal_id": id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Handled the review"], automaticOwner: true)
        c.settlePullRequestWatches()
        XCTAssertNil(watch().wake); XCTAssertEqual(watch().status, .unchanged)
    }

    @MainActor func testFailuresWakeTheLeadOnceUntilAPollSucceeds() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try update(c, id, owner, [["condition": "A", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": url]],
                                      ["condition": "B", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": url, "wake_on": ["ci"]]]])
        let key = c.state.goals![0].checks[0].prWatch!.key
        let generation = c.state.goals![0].reviewGeneration
        let t = Date()
        for n in 0..<6 { c.applyPullRequestPoll(key, pr: pr, result: .failure(YmuxError.message("gh: HTTP 401 Bad credentials")), login: nil, startedAt: t + Double(n), now: t + Double(n)) }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 1, "One wake-up for the goal, for both checks")
        let reason = c.state.goals![0].reviewEvents!.last!.reason
        XCTAssertTrue(reason.hasPrefix("A watched PR can't be polled: “A”, “B”"), reason)
        XCTAssertTrue(reason.contains("Bad credentials"))
        XCTAssertEqual(c.state.goals![0].checks[0].prWatch?.watch.status, .error("gh: HTTP 401 Bad credentials"))
        let wait = object(c.checkInfo(c.state.goals![0].checks[0])["trigger"])
        XCTAssertEqual(wait["status"] as? String, "error")
        XCTAssertEqual(wait["last_error"] as? String, "gh: HTTP 401 Bad credentials")
        XCTAssertNotNil(wait["last_poll_at"])
        XCTAssertNotNil(wait["baseline_at"])
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot()), login: "me", startedAt: t + 10, now: t + 10)
        XCTAssertEqual(c.state.goals![0].checks[0].prWatch?.watch.status, .unchanged)
        for n in 0..<3 { c.applyPullRequestPoll(key, pr: pr, result: .failure(YmuxError.message("timeout")), login: nil, startedAt: t + 20 + Double(n), now: t + 20 + Double(n)) }
        XCTAssertEqual(c.state.goals![0].reviewGeneration, generation + 2)
    }

    /// The prompt carries the wake-up; once the provider accepts the turn, the baseline moves.
    @MainActor func testTheReviewPromptCarriesTheChangeAndAcceptanceConfirmsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-pr-watch-delivery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        c.ghExecutable = "/nonexistent/gh"
        c.state.settings.claudeExecutable = "/usr/bin/true"
        var front = Session(projectID: root.path, title: "Front", workspace: root.path, manager: true); front.threadID = "front-thread"
        c.state.sessions = [front]
        c.projects = [Project(name: "Fixture", path: root.path, workspaces: [])]
        let created = try c.updateGoal(managerID: front.id, args: ["title": "One", "project_ids": [root.path]])
        var lead = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        lead.parentID = front.id; lead.coordinatorGoalID = created.id; lead.coordinatorGeneration = 1; lead.threadID = "lead-thread"
        lead.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        c.claudePlugins[lead.id] = root.appendingPathComponent("binding"); c.claudeReady.insert(lead.id); c.claudeHeartbeats[lead.id] = Date()
        c.state.sessions.append(lead)
        try c.activateGoalCoordinator(created.id, coordinatorID: lead.id, expectedRevision: created.revision)
        for j in c.state.goals![0].reviewEvents!.indices { c.state.goals?[0].reviewEvents?[j].delivery = "consumed" }
        c.state.goals?[0].reviewState = "none"
        var check = GoalCheck(condition: "Reviewer answers", method: "Read the PR", nextCheck: Date().addingTimeInterval(3600))
        check.prWatch = try PullRequestWatch.parse(["url": url], now: Date().addingTimeInterval(-10))
        c.state.goals?[0].checks = [check]; c.state.goals?[0].workState = "external"
        let key = check.prWatch!.key
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot()), login: "me", startedAt: Date(), now: Date())
        // "Poll now" doesn't wait for the quiet period.
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot(reviews: [(30, "bob", "APPROVED")], decision: "APPROVED")), login: "me", startedAt: Date(), forced: [check.id], now: Date())
        XCTAssertNotNil(c.state.goals![0].checks[0].prWatch?.watch.wake)

        let dispatch = try XCTUnwrap(c.goalWorkTasks[created.id])
        var command: Object?
        for _ in 0..<500 {
            c.claudeHeartbeats[lead.id] = Date()
            if let first = c.claudeCommands[lead.id]?.first { command = first; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let sent = try XCTUnwrap(command)
        let text = string(sent["text"])
        XCTAssertTrue(text.contains("ymux goal reconciliation for IDs: \(created.id)"), text)
        XCTAssertTrue(text.contains("A watched PR changed: Reviewer answers\npr: https://github.com/o/r/pull/7"), text)
        XCTAssertTrue(text.contains("+ review 30 bob APPROVED https://github.com/o/r/pull/7#pullrequestreview-30"), text)
        c.settlePullRequestWatches()
        XCTAssertNotNil(c.state.goals![0].checks[0].prWatch?.watch.wake, "Still being sent")
        _ = try await c.claudeRequest(lead.id, operation: "event", body: ["binding": "binding", "kind": "started", "threadId": lead.threadID, "turnId": "t1"])
        _ = try await c.claudeRequest(lead.id, operation: "ack", body: ["binding": "binding", "id": string(sent["id"]), "result": ["turn": ["id": "t1"]]])
        await dispatch.value
        c.settlePullRequestWatches()
        let watch = try XCTUnwrap(c.state.goals![0].checks[0].prWatch?.watch)
        XCTAssertNil(watch.wake); XCTAssertTrue(watch.baseline!.contains { $0.hasPrefix("review 30 bob") })
    }

    // MARK: gh

    /// A fake gh that records its arguments and environment and answers from fixture files.
    func fakeGH(in folder: URL, script body: String? = nil) throws -> URL {
        let gh = folder.appendingPathComponent("gh")
        let main = String(decoding: PullRequestWatchTests.wrap(["state": "MERGED", "isDraft": false, "reviewDecision": "APPROVED",
                                                                "commits": ["nodes": [PullRequestWatchTests.commit("ddddddd9", name: "Dee", login: "dee", ci: "FAILURE")]],
                                                                "reviews": PullRequestWatchTests.page([PullRequestWatchTests.review(5, "dee", "APPROVED")]),
                                                                "comments": PullRequestWatchTests.page([]), "reviewThreads": PullRequestWatchTests.page([])]), as: UTF8.self)
        try main.write(to: folder.appendingPathComponent("main.json"), atomically: true, encoding: .utf8)
        let script = body ?? """
        #!/bin/sh
        dir="$(dirname "$0")"
        printf '%s %s\\n' "$1" "$2" >> "$dir/calls.log"
        env > "$dir/env.log"
        case "$*" in
          "api user --hostname github.com --jq .login") echo me ;;
          *"api graphql --hostname github.com -f query="*) cat "$dir/main.json" ;;
          *) echo "unexpected" >&2; exit 1 ;;
        esac
        """
        try script.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        return gh
    }

    func testGHRunsWithAFixedEnvironmentAndADeadline() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-fake-gh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        let gh = try fakeGH(in: folder)
        setenv("YMUX_SECRET_FOR_TEST", "leak", 1); defer { unsetenv("YMUX_SECRET_FOR_TEST") }
        let result = try GitHubCLI.poll(pr, executable: gh.path, knownLogin: nil)
        XCTAssertEqual(result.login, "me")
        XCTAssertEqual(PullRequestLines.lines(result.snapshot, pr: pr, filters: .init(wakeOn: Set(PullRequestWatch.kinds), ignoreAuthors: [], ignoreBots: false, ownLogin: result.login)),
                       ["pr github.com/o/r#7", "state MERGED", "draft false", "review_decision APPROVED",
                        "review 5 dee APPROVED https://github.com/o/r/pull/7#pullrequestreview-5", "push ddddddd dee", "ci failure"])
        let env = try String(contentsOf: folder.appendingPathComponent("env.log"), encoding: .utf8).split(separator: "\n").map { String($0.split(separator: "=", maxSplits: 1)[0]) }
        // The shell adds PWD, SHLVL and _ itself.
        XCTAssertEqual(Set(env).subtracting(["PWD", "SHLVL", "_", "OLDPWD"]), ["HOME", "USER", "LANG", "PATH"])
        let values = try String(contentsOf: folder.appendingPathComponent("env.log"), encoding: .utf8)
        XCTAssertTrue(values.contains("PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin\n"))
        XCTAssertTrue(values.contains("HOME=" + NSHomeDirectory() + "\n"), values)
        let calls = try String(contentsOf: folder.appendingPathComponent("calls.log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.map(String.init), ["api user", "api graphql"])
        // A gh that hangs is stopped.
        let slow = try fakeGH(in: folder, script: "#!/bin/sh\nsleep 30\n")
        let start = Date()
        XCTAssertThrowsError(try GitHubCLI.run(slow.path, ["api", "user"], timeout: 1)) { XCTAssertTrue($0.localizedDescription.contains("didn't finish within 1 seconds"), $0.localizedDescription) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        // A failing gh reports its error.
        let failing = try fakeGH(in: folder, script: "#!/bin/sh\necho 'To get started with GitHub CLI, please run:  gh auth login' >&2\nexit 4\n")
        XCTAssertThrowsError(try GitHubCLI.run(failing.path, ["api", "user"])) { XCTAssertTrue($0.localizedDescription.contains("gh auth login"), $0.localizedDescription) }
        XCTAssertThrowsError(try GitHubCLI.poll(pr, executable: nil, knownLogin: nil)) { XCTAssertTrue($0.localizedDescription.contains("isn't installed")) }
    }

    /// Several checks of one pull request share each poll, each with its own filters.
    @MainActor func testTheTickPollsEachPullRequestOnceAndAppliesEachChecksFilters() async throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("gh"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        c.ghExecutable = try fakeGH(in: folder).path
        _ = try update(c, id, owner, [["condition": "Reviews", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": url, "wake_on": ["review"]]],
                                      ["condition": "CI", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": url + "/checks", "wake_on": ["ci"], "every_seconds": 60]]])
        c.pullRequestWatchTick()
        c.pullRequestWatchTick()
        for _ in 0..<1000 where !c.pullRequestPollsRunning.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let checks = c.state.goals![0].checks
        XCTAssertEqual(checks[0].prWatch?.watch.baseline, ["pr github.com/o/r#7", "review_decision APPROVED", "review 5 dee APPROVED https://github.com/o/r/pull/7#pullrequestreview-5"])
        XCTAssertEqual(checks[1].prWatch?.watch.baseline, ["pr github.com/o/r#7", "ci failure"])
        let calls = try String(contentsOf: folder.appendingPathComponent("calls.log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.filter { $0.contains("graphql") }.count, 1, "One poll for both checks")
        // Not due again before the shortest interval; the login is remembered.
        c.pullRequestWatchTick()
        XCTAssertTrue(c.pullRequestPollsRunning.isEmpty)
        // "Poll now" polls at once.
        c.pollPullRequestWatchNow(goalID: id, checkID: checks[0].id)
        XCTAssertFalse(c.pullRequestPollsRunning.isEmpty)
        for _ in 0..<1000 where !c.pullRequestPollsRunning.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let after = try String(contentsOf: folder.appendingPathComponent("calls.log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(after.filter { $0.contains("graphql") }.count, 2)
        XCTAssertEqual(after.filter { $0.contains("api user") }.count, 1)
        // Two pull requests on a host whose login isn't known yet: the login is read once.
        c.gitHubLogins = [:]; c.pullRequestPolls = [:]
        _ = try update(c, id, owner, [["condition": "Reviews", "check_method": "Read", "next_check_at": later(), "rearm": true, "pr_watch": ["url": url, "wake_on": ["review"]]],
                                      ["condition": "Other", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": "https://github.com/o/r/pull/8"]]])
        for _ in 0..<1000 where c.state.goals![0].checks.contains(where: { $0.prWatch?.watch.lastPollAt == nil }) {
            c.pullRequestWatchTick(); try await Task.sleep(for: .milliseconds(5))
        }
        let logins = try String(contentsOf: folder.appendingPathComponent("calls.log"), encoding: .utf8).split(separator: "\n").filter { $0.contains("api user") }
        XCTAssertEqual(logins.count, 2, "One more login read for both pull requests")
        // A snoozed goal's watches don't poll.
        try c.setGoalStatus(id, status: "snoozed", until: Date().addingTimeInterval(3600))
        c.pullRequestPolls = [:]
        c.pullRequestWatchTick()
        XCTAssertTrue(c.pullRequestPollsRunning.isEmpty)
    }

    /// Watches are saved with the goal, so a restart keeps the baseline and pending wake-up.
    @MainActor func testWatchesSurviveARestart() throws {
        let (c, root, id, owner) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try update(c, id, owner, [["condition": "A", "check_method": "Read", "next_check_at": later(), "pr_watch": ["url": url, "ignore_authors": ["svc-*"]]]])
        let key = c.state.goals![0].checks[0].prWatch!.key
        c.applyPullRequestPoll(key, pr: pr, result: .success(snapshot()), login: "me", startedAt: Date(), now: Date())
        XCTAssertNotNil(c.state.goals![0].checks[0].prWatch?.watch.baseline)
        let saved = try JSONDecoder().decode(Goal.self, from: JSONEncoder().encode(c.state.goals![0]))
        XCTAssertEqual(saved.checks.first?.prWatch, c.state.goals![0].checks[0].prWatch)
        // An older check without a watch still decodes.
        let old = try JSONDecoder().decode(GoalCheck.self, from: Data(#"{"id":"x","condition":"c","method":"m","nextCheck":0}"#.utf8))
        XCTAssertNil(old.prWatch)
    }
}
