import XCTest
@testable import YmuxCore

/// #444: watches and script triggers keep polling every `every_seconds` while the app runs,
/// whatever the maintenance loop is waiting on (a connect that restores sessions, a delivery).
/// Uses a fake `gh` and a local script, never the network.
@MainActor final class WatchSchedulingTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private struct World { let c: Coordinator; let root: URL; let lead: Session; let goalID: String; let calls: URL; let runs: URL }

    /// A goal with a pull request watch, an issue watch and an approved script trigger, each at 60 s.
    private func world(script: String = "echo same", env: [String] = [], timeout: Int? = nil, prPoll: String? = nil) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-watch-schedule-" + UUID().uuidString)
        roots.append(root)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        // No Codex: the maintenance tick's connect fails at once, as on a Mac without it.
        c.state.settings.executable = root.appendingPathComponent("no-codex").path
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true)
        lead.threadID = "lead-thread"
        var goal = Goal(managerID: lead.id, title: "Wait for the PR")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        c.state.sessions = [lead]; c.state.goals = [goal]
        // A fake gh: logs each call's arguments, answers the login, and fails each query
        // unless given a pull request state to return.
        let calls = root.appendingPathComponent("gh-calls.log"), gh = root.appendingPathComponent("gh")
        let queryResponse = prPoll.map { state in
            #"echo '{"data":{"repository":{"pullRequest":{"state":"\#(state)"}}}}'"#
        } ?? #"echo "offline" >&2; exit 1"#
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(calls.path)'
        case "$*" in
          "api user --hostname github.com --jq .login") echo me ;;
          *) \(queryResponse) ;;
        esac
        """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        c.ghExecutable = gh.path
        // A script trigger that counts its runs.
        let runs = root.appendingPathComponent("runs.log")
        var proposal: Object = ["id": "count.runs", "title": "Counts runs", "description": "Prints one line; counts its runs.",
                                "script": "#!/bin/sh\necho run >> '\(runs.path)'\n\(script)\n", "params": [] as [Object]]
        if !env.isEmpty { proposal["env"] = env }
        if let timeout { proposal["timeout_seconds"] = timeout }
        let proposed = try c.proposeTrigger(lead, args: proposal)
        try c.decideTrigger(id: "count.runs", version: string(proposed["version"]), decision: .approve)
        let later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86400))
        _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "external", "external_checks": [
            ["condition": "PR reviewed", "check_method": "gh pr view", "next_check_at": later, "pr_watch": ["url": "https://github.com/o/r/pull/7", "every_seconds": 60]],
            ["condition": "New issues", "check_method": "gh issue list", "next_check_at": later, "issue_watch": ["repo": "o/i", "every_seconds": 60]],
            ["condition": "Script", "check_method": "run it", "next_check_at": later, "trigger": ["name": "count.runs", "every_seconds": 60]],
        ] as [Object]], automaticOwner: true)
        return World(c: c, root: root, lead: lead, goalID: goal.id, calls: calls, runs: runs)
    }

    /// Polls so far: pull request, issue and trigger.
    private func counts(_ w: World) -> (pr: Int, issues: Int, trigger: Int) {
        let calls = ((try? String(contentsOf: w.calls, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("graphql") }
        let runs = ((try? String(contentsOf: w.runs, encoding: .utf8)) ?? "").split(separator: "\n").count
        let issues = calls.filter { $0.contains("issues(states: OPEN") }.count
        return (calls.count - issues, issues, runs)
    }
    private func waitUntil(_ seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }
    /// Makes every watch due again, as `every_seconds` passing would.
    private func makeDue(_ c: Coordinator) {
        for key in c.pullRequestPolls.keys { c.pullRequestPolls[key] = .distantPast }
        for i in c.state.goals!.indices { for j in c.state.goals![i].checks.indices { c.state.goals![i].checks[j].trigger?.watch.lastPollAt = .distantPast } }
    }

    /// The 0.299.0 failure: after the first tick, the maintenance loop waited on a connect that
    /// was still restoring sessions, and no watch polled again for hours.
    func testWatchesKeepPollingWhileTheMaintenanceLoopIsBusy() async throws {
        let w = try world(), c = w.c
        c.systemFullyAwake = { true }
        c.startMaintenance(); defer { c.stopMaintenance() }
        try await waitUntil { let n = self.counts(w); return n.pr >= 1 && n.issues >= 1 && n.trigger >= 1 }
        XCTAssertEqual(counts(w).pr, 1); XCTAssertEqual(counts(w).issues, 1); XCTAssertEqual(counts(w).trigger, 1)
        try await waitUntil { c.pullRequestPollsRunning.isEmpty }
        // A connect is now restoring a session that doesn't finish: the maintenance tick waits.
        c.restoringSessionIDs = ["a-session-that-never-restores"]
        for round in 2...3 {
            makeDue(c)
            try await waitUntil { let n = self.counts(w); return n.pr >= round && n.issues >= round && n.trigger >= round }
            let n = counts(w)
            XCTAssertEqual([n.pr, n.issues, n.trigger], [round, round, round], "poll \(round) of each kind")
            try await waitUntil { c.pullRequestPollsRunning.isEmpty }
        }
        c.restoringSessionIDs = []
    }

    // MARK: Watch wake delivery

    private func prepareIdleLead(_ w: World) async {
        await w.c.goalWorkTasks[w.goalID]?.value
        w.c.state.settings.claudeExecutable = "/usr/bin/true"
        w.c.state.sessions[0].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        w.c.claudePlugins[w.lead.id] = w.root.appendingPathComponent("binding")
        w.c.claudeReady.insert(w.lead.id)
        w.c.claudeHeartbeats[w.lead.id] = Date()
        w.c.systemFullyAwake = { true }
    }

    private func queuePRWake(_ w: World, at now: Date = Date()) throws {
        let check = w.c.state.goals![0].checks[0]
        let watch = try XCTUnwrap(check.prWatch)
        let pr = try XCTUnwrap(watch.pullRequest)
        var prSnapshot = PullRequestSnapshot()
        prSnapshot.state = "OPEN"
        w.c.applyPullRequestPoll(watch.key, pr: pr, result: .success(prSnapshot), login: "me", startedAt: now, now: now)
        prSnapshot.state = "MERGED"
        w.c.applyPullRequestPoll(watch.key, pr: pr, result: .success(prSnapshot), login: "me", startedAt: now, forced: [check.id], now: now)
    }

    private func acceptWake(_ w: World, matching evidence: String, retryCheck: GoalCheck? = nil) async throws {
        let c = w.c
        try await waitUntil(2) { c.claudeCommands[w.lead.id]?.isEmpty == false }
        let command = try XCTUnwrap(c.claudeCommands[w.lead.id]?.first, "An idle lead should get the watch wake within 2 seconds")
        XCTAssertTrue(string(command["text"]).contains(evidence), string(command["text"]))
        if let retryCheck {
            // One click while the delivery is in flight and one once the turn is open.
            c.pollPullRequestWatchNow(goalID: w.goalID, checkID: retryCheck.id)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(c.claudeCommands[w.lead.id]?.count, 1)
        }
        let turn = ["binding": "binding", "threadId": w.lead.threadID, "turnId": "watch-turn"]
        _ = try await c.claudeRequest(w.lead.id, operation: "event", body: turn.merging(["kind": "started"]) { _, new in new })
        if let retryCheck { c.pollPullRequestWatchNow(goalID: w.goalID, checkID: retryCheck.id) }
        _ = try await c.claudeRequest(w.lead.id, operation: "ack", body: ["binding": "binding", "id": string(command["id"]), "result": ["turn": ["id": "watch-turn"]]])
        await c.goalWorkTasks[w.goalID]?.value
        try await waitUntil { c.pullRequestPollsRunning.isEmpty }
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["delivered"])
        XCTAssertEqual(c.state.receipts.count, 1)
        XCTAssertTrue(c.claudeCommands[w.lead.id]?.isEmpty ?? true)
    }

    func testPRWakeReachesAnIdleLeadDuringAnotherSessionsRestore() async throws {
        let w = try world(), c = w.c
        await prepareIdleLead(w)
        c.restoringSessionIDs = ["another-session-still-restoring"]
        c.startMaintenance(); defer { c.stopMaintenance() }
        try queuePRWake(w)
        try await acceptWake(w, matching: "+ state MERGED")
        XCTAssertTrue(c.isConnecting)
    }

    func testIssueWakeReachesAnIdleLeadWithoutMaintenanceDelivery() async throws {
        let w = try world()
        await prepareIdleLead(w)
        let watch = try XCTUnwrap(w.c.state.goals![0].checks[1].issueWatch)
        let repo = try XCTUnwrap(watch.repository)
        let now = Date()
        w.c.applyIssuePoll(watch.key, repo: repo, result: .success(.init(issues: [])), login: "me", startedAt: now, now: now)
        let opened = IssueSnapshot(issues: [.init(number: 446, author: "me", labels: [], comments: [])])
        w.c.applyIssuePoll(watch.key, repo: repo, result: .success(opened), login: "me", startedAt: now, now: now)
        try await acceptWake(w, matching: "+ issue #446 open by me")
    }

    func testScriptWakeReachesAnIdleLeadWithoutMaintenanceDelivery() async throws {
        let w = try world()
        await prepareIdleLead(w)
        let entry = try XCTUnwrap(w.c.activeScriptWaits().first)
        let key = entry.wait.key(version: entry.version.version)
        let now = Date()
        w.c.applyTriggerPoll(key, version: entry.version.version, result: .success(["same"]), startedAt: now, now: now)
        w.c.applyTriggerPoll(key, version: entry.version.version, result: .success(["same", "new line"]), startedAt: now, now: now)
        try await acceptWake(w, matching: "+ new line")
    }

    func testTriggerDecisionsThatNeedFollowUpReachAnIdleLeadWithoutMaintenance() async throws {
        for decision in [TriggerDecision.approve, .reject, .delete, .revoke] {
            let w = try world(), c = w.c
            let version: String
            if decision == .revoke {
                version = try XCTUnwrap(c.approvedTriggerVersion("count.runs")?.version)
            } else {
                let edit = try c.proposeTrigger(w.lead, args: ["id": "count.runs", "title": "Changed", "description": "Changed output", "script": "#!/bin/sh\necho changed\n"])
                version = string(edit["version"])
                var args: Object = ["goal_id": w.goalID, "expected_revision": c.state.goals![0].revision, "work_state": "human"]
                if decision != .reject { args["external_checks"] = [] as [Object] }
                _ = try c.updateGoal(managerID: w.lead.id, args: args)
            }
            await prepareIdleLead(w)
            try c.decideTrigger(id: "count.runs", version: version, decision: decision)
            let goal = c.state.goals![0]
            XCTAssertEqual(goal.humanActions, [])
            XCTAssertEqual(goal.workState, goal.checks.isEmpty ? "agent" : "external")
            XCTAssertNotEqual(c.phase(of: goal), .needsYou)
            XCTAssertEqual(goal.reviewState, "pending")
            XCTAssertEqual(goal.reviewEvents?.count, 1)
            try await acceptWake(w, matching: w.goalID)
        }
    }

    func testTriggerEnvironmentStaysOutOfTheWakePromptAndStoredData() async throws {
        let name = "FIXTURE_469_MARKER", marker = UUID().uuidString
        setenv(name, marker, 1); defer { unsetenv(name) }
        let w = try world(script: """
        test "${#FIXTURE_469_MARKER}" = 36 || exit 1
        if test -e seen; then echo ready; else touch seen; echo waiting; fi
        """, env: [name])
        let c = w.c
        await prepareIdleLead(w)
        c.scriptTriggerTick()
        try await waitUntil { c.pullRequestPollsRunning.isEmpty }
        let check = try XCTUnwrap(c.state.goals?[0].checks.last)
        XCTAssertEqual(check.trigger?.watch.baseline, ["waiting"])
        c.pollPullRequestWatchNow(goalID: w.goalID, checkID: check.id)
        try await waitUntil { c.claudeCommands[w.lead.id]?.first != nil }
        let prompt = try XCTUnwrap(c.claudeCommands[w.lead.id]?.first?["text"] as? String)
        XCTAssertFalse(prompt.contains(marker))
        try await acceptWake(w, matching: "+ ready")
        try c.persist("test.triggerEnvironment")
        c.flushSaves()
        let needle = Data(marker.utf8)
        XCTAssertNil(try JSONEncoder().encode(c.triggerList()).range(of: needle))
        XCTAssertNil(try JSONSerialization.data(withJSONObject: c.triggerTool("ymux_list_triggers", session: w.lead, args: ["include_script": true])).range(of: needle))
        let files = try XCTUnwrap(FileManager.default.enumerator(at: w.root, includingPropertiesForKeys: [.isRegularFileKey]))
        var scanned = Set<String>()
        for case let file as URL in files.allObjects where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            scanned.insert(file.lastPathComponent)
            XCTAssertNil(try Data(contentsOf: file).range(of: needle), file.lastPathComponent)
        }
        XCTAssertTrue(scanned.isSuperset(of: ["ymux.sqlite", "ymux.sqlite-wal", "runs.log"]))
    }

    func testPollNowRetriesTheSameWakeWithoutDuplicatingDelivery() async throws {
        let w = try world(prPoll: "MERGED"), c = w.c
        await prepareIdleLead(w)
        // The lead is already working when the change arrives.
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "prior-turn"
        try queuePRWake(w)
        await c.goalWorkTasks[w.goalID]?.value
        let check = c.state.goals![0].checks[0]
        let wake = try XCTUnwrap(check.trigger?.watch.wake)
        XCTAssertEqual(c.state.goals![0].reviewEvents?.first?.delivery, "pending")
        XCTAssertTrue(c.claudeCommands[w.lead.id]?.isEmpty ?? true)
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        // The new poll sees no new change. The manual retry also skips a prior send's delay.
        c.noteUpdateNotSent(w.lead.id, error: YmuxError.message("Fixture refusal"))
        c.pollPullRequestWatchNow(goalID: w.goalID, checkID: check.id)
        try await acceptWake(w, matching: "+ state MERGED", retryCheck: check)
        XCTAssertEqual(c.state.goals![0].reviewEvents?.first?.id, wake.eventID)
        XCTAssertGreaterThan(counts(w).pr, 0)
    }

    func testReadGoalMarksAnOldUndeliveredWatchWakeUntilItIsDelivered() throws {
        let w = try world(), c = w.c
        let queuedAt = Date()
        try queuePRWake(w, at: queuedAt)
        let check = c.state.goals![0].checks[0]
        func info(after seconds: Double) -> Object {
            c.checkInfo(check, goal: c.state.goals![0], now: queuedAt.addingTimeInterval(seconds))
        }
        let queued = info(after: 179)
        XCTAssertNil(queued["pr_watch"])
        XCTAssertNotNil(queued["watch_wake_queued_at"])
        XCTAssertEqual(object(queued["trigger"])["status"] as? String, "changed_update_queued")
        XCTAssertNil(queued["watch_wake_stale"])
        XCTAssertEqual(info(after: 181)["watch_wake_stale"] as? Bool, true)
        XCTAssertTrue((info(after: 181)["watch_wake_note"] as? String)?.contains("not delivered") == true)
        c.state.goals?[0].reviewEvents?[0].delivery = "sending"
        XCTAssertEqual(info(after: 181)["watch_wake_stale"] as? Bool, true)
        c.state.goals?[0].reviewEvents?[0].delivery = "delivered"
        XCTAssertNil(info(after: 181)["watch_wake_stale"])
        c.state.goals?[0].reviewEvents?[0].delivery = "consumed"
        XCTAssertNil(info(after: 181)["watch_wake_stale"])
        c.state.goals?[0].reviewEvents = []
        XCTAssertNil(info(after: 181)["watch_wake_stale"])
    }

    // MARK: With the watch clock

    /// A clock the test moves, and the loop's ticks at its time: two, since while a host's `gh`
    /// login isn't known only one poll of that host runs, and the next tick starts the other.
    private final class Clock { var now = Date() }
    private func tick(_ c: Coordinator, _ clock: Clock, advance: TimeInterval) async throws {
        clock.now = clock.now.addingTimeInterval(advance)
        for _ in 0..<2 {
            c.watchTick()
            try await waitUntil { c.pullRequestPollsRunning.isEmpty }
        }
    }

    /// Every kind polls again each interval: after failed polls (every gh query here fails),
    /// after a "Poll now" and with nothing else running the maintenance loop.
    func testEachWatchPollsEveryIntervalAfterFailuresAndPollNow() async throws {
        let w = try world(), c = w.c, clock = Clock()
        c.watchClock = { clock.now }; c.systemFullyAwake = { true }; c.maintenanceEnabled = true
        try await tick(c, clock, advance: 0)
        XCTAssertTrue(counts(w) == (1, 1, 1), "\(counts(w))")
        // Not due before the interval.
        try await tick(c, clock, advance: 30)
        XCTAssertTrue(counts(w) == (1, 1, 1), "\(counts(w))")
        for round in 2...4 {
            try await tick(c, clock, advance: round == 2 ? 30 : 60)
            XCTAssertTrue(counts(w) == (round, round, round), "round \(round): \(counts(w))")
        }
        let checks = c.state.goals![0].checks
        XCTAssertEqual(checks[0].prWatch?.watch.failures, 4, "the pull request's polls failed and went on")
        XCTAssertTrue(c.state.goals![0].reviewEvents?.contains { $0.reason.hasPrefix("A watched PR can't be polled") } == true)
        // Poll now polls at once, and the interval goes on from it.
        c.pollPullRequestWatchNow(goalID: w.goalID, checkID: checks[0].id)
        try await waitUntil { c.pullRequestPollsRunning.isEmpty }
        XCTAssertEqual(counts(w).pr, 5)
        try await tick(c, clock, advance: 61)
        XCTAssertTrue(counts(w) == (6, 5, 5), "\(counts(w))")
        // Not in a maintenance wake (#412), and on again after it.
        c.systemFullyAwake = { false }
        try await tick(c, clock, advance: 61)
        XCTAssertTrue(counts(w) == (6, 5, 5), "\(counts(w))")
        c.systemFullyAwake = { true }
        try await tick(c, clock, advance: 1)
        XCTAssertTrue(counts(w) == (7, 6, 6), "\(counts(w))")
    }

    /// A script trigger whose run times out runs again at its interval.
    func testATimedOutTriggerRunsAgain() async throws {
        let w = try world(script: "sleep 5", timeout: 1), c = w.c, clock = Clock()
        c.watchClock = { clock.now }; c.systemFullyAwake = { true }; c.maintenanceEnabled = true
        for round in 1...2 {
            try await tick(c, clock, advance: round == 1 ? 0 : 61)
            XCTAssertEqual(counts(w).trigger, round)
            XCTAssertEqual(c.state.goals![0].checks[2].trigger?.watch.failures, round)
        }
    }

    /// A rearmed watch polls on the next tick, before its interval has passed since the last poll,
    /// and takes its baseline from that poll (#444): a change after the rearm can't become part of it.
    func testARearmedWatchPollsAtOnceAndTakesItsBaselineThen() async throws {
        let w = try world(), c = w.c, clock = Clock()
        c.watchClock = { clock.now }; c.systemFullyAwake = { true }; c.maintenanceEnabled = true
        try await tick(c, clock, advance: 0)
        XCTAssertEqual(c.state.goals![0].checks[2].trigger?.watch.baseline, ["same"])
        try await tick(c, clock, advance: 10)
        XCTAssertEqual(counts(w).trigger, 1, "not due yet")
        // The lead rearms the trigger 10 s after its last poll.
        clock.now = clock.now.addingTimeInterval(1)
        let later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86400))
        let checks: [Object] = [["id": c.state.goals![0].checks[2].id, "condition": "Script", "check_method": "run it", "next_check_at": later, "rearm": true, "trigger": ["name": "count.runs", "every_seconds": 60]]]
        _ = try c.updateGoal(managerID: w.lead.id, args: ["goal_id": w.goalID, "expected_revision": c.state.goals![0].revision, "work_state": "external", "external_checks": checks], automaticOwner: true)
        XCTAssertNil(c.state.goals![0].checks[0].trigger?.watch.baseline)
        try await tick(c, clock, advance: 1)
        XCTAssertEqual(counts(w).trigger, 2, "the rearmed trigger polled at once")
        let watch = try XCTUnwrap(c.state.goals![0].checks[0].trigger?.watch)
        XCTAssertEqual(watch.baseline, ["same"])
        XCTAssertEqual(watch.baselineAt, clock.now)
        // Then it polls at its interval again.
        try await tick(c, clock, advance: 30)
        XCTAssertEqual(counts(w).trigger, 2)
        try await tick(c, clock, advance: 31)
        XCTAssertEqual(counts(w).trigger, 3)
    }

    /// A watch that hasn't polled for more than 3 × its interval is marked for the lead (#444).
    func testAStaleWatchIsMarkedInTheGoalForTheLead() throws {
        let w = try world(), c = w.c
        let now = Date()
        func checkInfo(_ i: Int) -> Object { ((c.goalInfo(c.state.goals![0], details: true)["external_checks"] as? [Object]) ?? [])[i] }
        // Armed just now and not polled yet: not stale.
        XCTAssertNil(checkInfo(0)["watch_stale"])
        c.state.goals![0].checks[0].trigger?.watch.lastPollAt = now.addingTimeInterval(-170)
        XCTAssertNil(checkInfo(0)["watch_stale"], "within 3 intervals")
        c.state.goals![0].checks[0].trigger?.watch.lastPollAt = now.addingTimeInterval(-200)
        XCTAssertEqual(checkInfo(0)["watch_stale"] as? Bool, true)
        let note = try XCTUnwrap(checkInfo(0)["watch_note"] as? String)
        XCTAssertTrue(note.contains("Read the pull request yourself"), note)
        XCTAssertNotNil(c.state.goals![0].checks[0].watchStaleSince(now: now))
        // The issue watch and the trigger, armed long ago and never polled.
        for j in 1...2 { c.state.goals![0].checks[j].trigger?.watch.armedAt = now.addingTimeInterval(-3600) }
        XCTAssertTrue((checkInfo(1)["watch_note"] as? String)?.contains("the repository's issues") == true)
        XCTAssertEqual(checkInfo(2)["watch_stale"] as? Bool, true)
        // A script trigger that fails polls less often, and is measured against that.
        c.state.goals![0].checks[2].trigger?.watch.lastPollAt = now.addingTimeInterval(-300)
        c.state.goals![0].checks[2].trigger?.watch.failures = 5
        XCTAssertNil(checkInfo(2)["watch_stale"])
        // A snoozed goal's watches don't poll, so none is stale.
        try c.setGoalStatus(w.goalID, status: "snoozed", until: now.addingTimeInterval(3600))
        XCTAssertNil(checkInfo(0)["watch_stale"])
    }

    /// A maintenance tick that waits more than a minute is written down with its step (#444).
    func testAMaintenanceTickThatWaitsIsLogged() throws {
        let w = try world(), c = w.c
        c.maintenanceEnabled = true; c.systemFullyAwake = { false }
        let log = c.directory.appendingPathComponent("maintenance.log")
        c.beginMaintenanceTick(Date().addingTimeInterval(-30))
        c.maintenanceStep("connect (starts Codex and restores saved sessions)")
        c.restoringSessionIDs = ["ABCDEF12-0000"]
        c.watchTick()
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "not before a minute")
        c.maintenanceProgress.tickStartedAt = Date().addingTimeInterval(-61)
        c.watchTick(); c.watchTick()
        var lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1, "once until the wait doubles")
        XCTAssertTrue(lines[0].contains("maintenance tick waiting 61s at connect (starts Codex and restores saved sessions)"), String(lines[0]))
        XCTAssertTrue(lines[0].contains("restoring 1 session(s): ABCDEF12"), String(lines[0]))
        c.maintenanceProgress.tickStartedAt = Date().addingTimeInterval(-125)
        c.watchTick()
        c.restoringSessionIDs = []
        c.finishMaintenanceTick()
        lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[2].contains("maintenance tick finished after 125s; it waited at connect"), String(lines[2]))
        c.flushSaves()
    }
}

private func == (a: (pr: Int, issues: Int, trigger: Int), b: (Int, Int, Int)) -> Bool { a.pr == b.0 && a.issues == b.1 && a.trigger == b.2 }
