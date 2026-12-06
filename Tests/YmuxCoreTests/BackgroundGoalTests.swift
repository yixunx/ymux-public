import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #279: goals that run in the background. The sidebar lists them in Background unless
/// they're working or need the user, their lead may close them, and scheduled runs can
/// start in the background.
final class BackgroundGoalTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-background-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        var manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true)
        manager.threadID = "manager-thread"; c.state.sessions = [manager]
        return (c, manager.id)
    }
    @MainActor private func hosts(_ c: Coordinator) -> [MergedSidebar.Host] {
        c.projection.applyIfStale()
        return [MergedSidebar.Host(c.projection, id: nil)]
    }
    @MainActor private func section(_ c: Coordinator, _ phase: GoalPhase?) -> [String] {
        MergedSidebar.statusSections(hosts(c)).first { $0.phase == phase }.map { $0.nodes.map(\.id) } ?? []
    }
    @MainActor private func background(_ c: Coordinator) -> [String] { MergedSidebar.background(hosts(c)).map(\.id) }
    @MainActor private func current(_ c: Coordinator, _ id: String) -> Goal { c.state.goals!.first { $0.id == id }! }

    /// The owner's flow: the goal surfaces with a result to review, the owner says it's
    /// fine, the lead clears the request, and the goal goes back to Background by itself.
    /// Nothing on the way clears the flag; the lead then closes it.
    @MainActor func testSurfacesForReviewAndReturnsToBackgroundAfterTheOwnerApproves() throws {
        let (c, manager) = try fixture()
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Nightly maintenance", "background": true])
        XCTAssertEqual(goal.background, true)
        XCTAssertEqual(c.goalInfo(goal)["background"] as? Bool, true)
        XCTAssertEqual(c.goalInfo(goal)["agent_can_complete"] as? Bool, true, "a background goal's lead may close it")
        XCTAssertEqual(background(c), [goal.id], "idle: in Background")
        XCTAssertEqual(section(c, .idle), [])

        // The lead asks the owner to review a result: the goal comes out of Background.
        _ = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "work_state": "human",
                                                              "human_actions": ["Review the cleanup report and reply"], "completion_evidence": "Report written",
                                                              "ledger_message": "Found two stale branches; see the report."])
        XCTAssertEqual(section(c, .needsYou), [goal.id]); XCTAssertEqual(background(c), [])
        XCTAssertTrue(c.projection.goals[goal.id]!.background, "the row says it's a background goal")
        XCTAssertNotNil(current(c, goal.id).unseenUpdateAt, "a post that asks something of the owner marks the goal unread")

        // The owner opens it and replies. The reply removes the request (as for any goal),
        // and the flag stays.
        c.markGoalUpdatesSeen(goal.id)
        try c.replyToHumanAction(goal.id, action: "Review the cleanup report and reply", text: "I'm good with it")
        XCTAssertEqual(current(c, goal.id).background, true)
        XCTAssertEqual(current(c, goal.id).humanActions, [])
        XCTAssertEqual(section(c, .needsYou), [])

        // The lead's turn to read the reply: back in Background already, shown running (#295).
        var worker = Session(projectID: "meta", title: "Lead", workspace: "/tmp"); worker.parentID = manager; worker.goalID = goal.id
        worker.activeTurn = "turn-1"; worker.activity = "Running"
        c.state.sessions.append(worker)
        XCTAssertEqual(background(c), [goal.id]); XCTAssertEqual(section(c, .working), [])
        XCTAssertTrue(c.projection.goals[goal.id]!.showsRunning)

        // It clears what's left of the request and ends its turn: back in Background by itself.
        try c.acknowledgeInbox(manager, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        let cleared = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": current(c, goal.id).revision,
                                                                "work_state": "agent", "human_actions": [String](), "ledger_message": "Thanks, noted."])
        c.state.sessions.removeAll { $0.id == worker.id }
        XCTAssertEqual(cleared.background, true)
        XCTAssertEqual(background(c), [goal.id]); XCTAssertEqual(section(c, .needsYou), []); XCTAssertEqual(section(c, .working), [])
        XCTAssertNil(current(c, goal.id).unseenUpdateAt, "its post asked nothing, so nothing is unread")

        // A run-type goal's lead then closes it; it asked the owner, so it's in Done with its mark (#295).
        let done = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": cleared.revision, "status": "done",
                                                             "completion_evidence": "Owner approved the report", "ledger_message": "Closed after approval."])
        XCTAssertEqual(done.status, "done"); XCTAssertEqual(done.background, true)
        XCTAssertEqual(MergedSidebar.done(hosts(c)).map(\.id), [goal.id]); XCTAssertEqual(background(c), [])
        XCTAssertTrue(c.projection.goals[goal.id]!.background)
        XCTAssertNil(current(c, goal.id).unseenUpdateAt, "closing itself leaves nothing unread")
    }

    /// A background goal that works stays in Background (#295), shown running there.
    @MainActor func testWorkingBackgroundGoalIsShownWhileItWorks() throws {
        let (c, manager) = try fixture()
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Address ymux issues", "background": true])
        var worker = Session(projectID: "meta", title: "Worker", workspace: "/tmp"); worker.parentID = manager; worker.goalID = goal.id
        worker.activeTurn = "turn-1"; worker.activity = "Running"
        c.state.sessions.append(worker)
        XCTAssertEqual(section(c, .working), []); XCTAssertEqual(background(c), [goal.id])
        XCTAssertTrue(c.projection.goals[goal.id]!.showsRunning); XCTAssertEqual(MergedSidebar.backgroundRunning(hosts(c)), 1)
        let i = c.state.sessions.firstIndex { $0.id == worker.id }!
        c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle"
        XCTAssertEqual(background(c), [goal.id]); XCTAssertEqual(section(c, .working), [])

        // Waiting on a check is still Background; its subgoals stay with it.
        let child = try c.updateGoal(managerID: manager, args: ["title": "One issue", "parent_goal_id": goal.id])
        XCTAssertEqual(MergedSidebar.background(hosts(c)).first?.children?.map(\.id), [child.id])
        XCTAssertTrue(c.goalRunsInBackground(child), "a subgoal follows its top-level goal")
    }

    /// Grouped (#373) and snoozed goals stay where the user put them.
    @MainActor func testGroupedAndSnoozedBackgroundGoalsKeepTheirSections() throws {
        let (c, manager) = try fixture()
        let starred = try c.updateGoal(managerID: manager, args: ["title": "Starred", "background": true])
        let snoozed = try c.updateGoal(managerID: manager, args: ["title": "Snoozed", "background": true])
        try c.setGoalGroup(starred.id, to: try c.createGoalGroup(named: "Starred").id)
        try c.setGoalStatus(snoozed.id, status: "snoozed", until: Date().addingTimeInterval(3600))
        XCTAssertEqual(section(c, nil), [starred.id]); XCTAssertEqual(background(c), [])
        XCTAssertEqual(MergedSidebar.snoozed(hosts(c)).map(\.id), [snoozed.id])
    }

    /// Only the user moves an existing goal; the goal manager may create one in the
    /// background; leads, which only update their goal, can't set it.
    @MainActor func testWhoMaySetBackground() throws {
        let (c, manager) = try fixture()
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Plain"])
        XCTAssertNil(goal.background); XCTAssertEqual(c.goalInfo(goal)["agent_can_complete"] as? Bool, false)
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "background": true])) {
            XCTAssertTrue($0.localizedDescription.contains("Only the user"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["title": "Child", "parent_goal_id": goal.id, "background": true]))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["title": "Bad", "background": "yes"]))

        // The user moves it in and out: a new revision and a line in the discussion each time.
        try c.setGoalBackground(goal.id, true)
        var moved = current(c, goal.id)
        XCTAssertEqual(moved.background, true); XCTAssertEqual(moved.revision, goal.revision + 1)
        XCTAssertEqual(moved.ledgerEntries?.last?.body, "Moved the goal to the background.")
        try c.setGoalBackground(goal.id, true)
        XCTAssertEqual(current(c, goal.id).revision, moved.revision, "already there: nothing changes")
        try c.setGoalBackground(goal.id, false)
        moved = current(c, goal.id)
        XCTAssertNil(moved.background); XCTAssertEqual(moved.ledgerEntries?.last?.body, "Moved the goal out of the background.")
        let child = try c.updateGoal(managerID: manager, args: ["title": "Child", "parent_goal_id": goal.id])
        XCTAssertThrowsError(try c.setGoalBackground(child.id, true))
        try c.setGoalStatus(child.id, status: "done")
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertThrowsError(try c.setGoalBackground(goal.id, true))

    }

    @MainActor func testTheFlagSurvivesARestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-background-restart-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let id = try { () throws -> String in
            let c = try Coordinator(directory: root)
            let manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true); c.state.sessions = [manager]
            return try c.updateGoal(managerID: manager.id, args: ["title": "Kept", "background": true]).id
        }()
        let restored = try Coordinator(directory: root)
        XCTAssertEqual(restored.state.goals?.first { $0.id == id }?.background, true)
    }

    /// The usual completion checks still apply: a standing check keeps it open.
    @MainActor func testCompletionChecksStillApply() throws {
        let (c, manager) = try fixture()
        let next = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7 * 86400))
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Listener", "background": true, "work_state": "external",
                                                             "external_checks": [["condition": "New issues", "check_method": "gh", "next_check_at": next]]])
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "status": "done", "completion_evidence": "Nothing to do"]))
        XCTAssertThrowsError(try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "status": "done"]), "evidence is still needed")
        XCTAssertEqual(background(c), [goal.id], "waiting on its check: in Background")
    }

    /// A background goal's posts notify and mark it unread only when they ask something new.
    @MainActor func testOnlyRequestsNotify() throws {
        let (c, manager) = try fixture()
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Quiet", "background": true])
        let plain = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": goal.revision, "ledger_message": "Checked; all fine."])
        XCTAssertNil(plain.unseenUpdateAt)
        let post = try XCTUnwrap(plain.ledgerEntries?.last)
        XCTAssertTrue(GoalNotification.isAgentPost(post))
        XCTAssertNil(GoalNotification(goal: plain, entry: post, background: true))
        XCTAssertNotNil(GoalNotification(goal: plain, entry: post, background: false))
        let ask = try c.updateGoal(managerID: manager, args: ["goal_id": goal.id, "expected_revision": plain.revision, "work_state": "human",
                                                            "human_actions": ["Approve the release"], "ledger_message": "Ready to release."])
        XCTAssertNotNil(ask.unseenUpdateAt)
        XCTAssertEqual(GoalNotification(goal: ask, entry: ask.ledgerEntries!.last!, background: true)?.body, GoalNotification.needsYou)
    }

    /// An unread mark on a goal the user isn't meant to look at would ask them to clear it:
    /// none while it's in Background, working or not (#295), or once it's done.
    @MainActor func testNoUnreadDotWhileQuietInBackground() throws {
        let (c, manager) = try fixture()
        let quiet = try c.updateGoal(managerID: manager, args: ["title": "Quiet", "background": true])
        let plain = try c.updateGoal(managerID: manager, args: ["title": "Plain"])
        for id in [quiet.id, plain.id] { c.state.goals![c.state.goals!.firstIndex { $0.id == id }!].unseenUpdateAt = Date() }
        _ = hosts(c)
        XCTAssertFalse(c.projection.goals[quiet.id]!.showsUnreadDot); XCTAssertTrue(c.projection.goals[plain.id]!.showsUnreadDot)
        var worker = Session(projectID: "meta", title: "Worker", workspace: "/tmp"); worker.parentID = manager; worker.goalID = quiet.id
        worker.activeTurn = "turn-1"; worker.activity = "Running"
        c.state.sessions.append(worker)
        _ = hosts(c)
        XCTAssertFalse(c.projection.goals[quiet.id]!.showsUnreadDot, "while it works it stays in Background, quiet")
        c.state.sessions.removeAll { $0.id == worker.id }
        let followed = try c.createGoalGroup(named: "Followed")
        try c.setGoalGroup(quiet.id, to: followed.id)
        _ = hosts(c)
        XCTAssertTrue(c.projection.goals[quiet.id]!.showsUnreadDot, "a goal in a group is one the user follows")
        try c.setGoalGroup(quiet.id, to: nil)
        try c.setGoalStatus(quiet.id, status: "done"); try c.setGoalStatus(plain.id, status: "done")
        _ = hosts(c)
        XCTAssertFalse(c.projection.goals[quiet.id]!.showsUnreadDot); XCTAssertTrue(c.projection.goals[plain.id]!.showsUnreadDot)
    }

    // MARK: Scheduled runs

    @MainActor func testScheduledBackgroundRunsStartInTheBackgroundAndSkipWhileOneIsOpen() throws {
        let (c, manager) = try fixture()
        _ = manager
        let start = Date().addingTimeInterval(600)
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .interval, start: start, everyMinutes: 60))
        item.title = "Maintenance {{timestamp}}"; item.background = true
        let saved = try c.saveScheduledGoal(item, expectedRevision: nil)
        let first = saved.nextRun!.addingTimeInterval(60)
        c.runDueScheduledGoals(now: first)
        let run = try XCTUnwrap(c.state.goals?.first)
        XCTAssertEqual(run.background, true)
        XCTAssertEqual(c.goalInfo(run)["agent_can_complete"] as? Bool, true)

        // The next time comes while that goal is open: skipped, said so, moved on.
        let second = c.scheduledGoals[0].nextRun!.addingTimeInterval(60)
        c.runDueScheduledGoals(now: second)
        XCTAssertEqual(c.state.goals?.count, 1)
        let skipped = c.scheduledGoals[0]
        XCTAssertTrue(skipped.lastError?.contains("previous run's goal is still open") == true, skipped.lastError ?? "")
        XCTAssertEqual(skipped.lastGoalID, run.id); XCTAssertEqual(skipped.runCount, 1)
        XCTAssertGreaterThan(skipped.nextRun!, second)

        // Once it's done, the next run happens and clears the error.
        try c.setGoalStatus(run.id, status: "done")
        c.runDueScheduledGoals(now: skipped.nextRun!.addingTimeInterval(60))
        XCTAssertEqual(c.state.goals?.count, 2)
        XCTAssertNil(c.scheduledGoals[0].lastError); XCTAssertEqual(c.scheduledGoals[0].runCount, 2)

        // A schedule that isn't in the background runs regardless, as before.
        var plain = c.scheduledGoals[0]; plain.background = nil
        plain = try c.saveScheduledGoal(plain, expectedRevision: plain.revision)
        c.runDueScheduledGoals(now: plain.nextRun!.addingTimeInterval(60))
        c.runDueScheduledGoals(now: c.scheduledGoals[0].nextRun!.addingTimeInterval(60))
        XCTAssertEqual(c.state.goals?.count, 4)
        XCTAssertNil(c.state.goals?.last?.background)
    }

    @MainActor func testScheduledGoalToolSetsBackground() throws {
        let (c, _) = try fixture()
        let created = try c.scheduledGoalTool("ymux_update_scheduled_goal", args: ["title": "Daily", "background": true,
                                                                                 "schedule": ["repeat": "daily", "start": "2030-01-01T09:00:00"]])
        XCTAssertEqual(created["background"] as? Bool, true)
        let id = created["schedule_id"] as! String
        let off = try c.scheduledGoalTool("ymux_update_scheduled_goal", args: ["schedule_id": id, "expected_revision": created["revision"] as! Int, "background": false])
        XCTAssertEqual(off["background"] as? Bool, false)
        XCTAssertNil(c.scheduledGoals[0].background)
        XCTAssertThrowsError(try c.scheduledGoalTool("ymux_update_scheduled_goal", args: ["schedule_id": id, "expected_revision": off["revision"] as! Int, "background": 1]))
    }
}

/// The host API's part (#279): the flag on summaries and scheduled goals, and `goal.setBackground`.
@MainActor final class HostBackgroundGoalTests: XCTestCase {
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { pipes = [] }

    func testSetBackgroundFromAClientAndTheSummaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-background-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        var manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true); manager.threadID = "t"
        c.state.sessions = [manager]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Maintenance"])
        let service = HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9")
        XCTAssertTrue(service.features.contains("goal.background"))
        XCTAssertEqual(HostAPI.Method.goalSetBackground.version, 1)

        let pipe = MemoryPipe(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        let supported = await client.supports(.goalBackground)
        XCTAssertTrue(supported)
        let requestID = UUID().uuidString
        await client.send(.setBackground(HostAPI.GoalBackground(goalID: goal.id, background: true, requestID: requestID)))
        var outcome: HostClient.Outcome?
        for _ in 0..<200 { outcome = await client.outcomes[requestID]; if outcome != nil { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        guard case .done(let result)? = outcome else { return XCTFail("no result") }
        XCTAssertEqual(result.outcome, "updated"); XCTAssertFalse(result.duplicate)
        XCTAssertEqual(c.state.goals?.first?.background, true)
        var summary: HostAPI.GoalSummary?
        for _ in 0..<200 { summary = await client.goals[goal.id]; if summary?.background == true { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(summary?.background, true); XCTAssertEqual(summary?.inBackground, true)

        let again = try service.setBackground(HostAPI.GoalBackground(goalID: goal.id, background: true, requestID: UUID().uuidString))
        XCTAssertTrue(again.duplicate)
        XCTAssertThrowsError(try service.setBackground(HostAPI.GoalBackground(goalID: "missing", background: true, requestID: UUID().uuidString)))

        // The workspace a Mac client reads carries it, and maps back.
        let wire = HostWorkspaceMapping.goal(c.state.goals!.first!)
        XCTAssertEqual(wire.background, true)
        XCTAssertEqual(HostWorkspaceMapping.goal(wire, entries: []).background, true)

        // Scheduled goals say whether they run in the background.
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date().addingTimeInterval(86400)))
        item.title = "Daily"; item.background = true
        try c.saveScheduledGoal(item, expectedRevision: nil)
        XCTAssertEqual(service.scheduledGoalsList().scheduledGoals.first?.background, true)
    }

    /// An older host has no `goal.setBackground`: the remote host says so instead of queuing it.
    func testOlderHostDecodesWithoutTheFields() throws {
        let json = #"{"id":"g","title":"t","status":"active","viewStatus":"active","phase":"idle","phaseTitle":"Idle","needsYouCount":0,"humanActions":[],"unseen":false,"unseenUpdates":false,"unseenReviewReplies":false,"running":false,"starred":false,"projectIDs":[],"order":0,"updatedAt":0}"#
        let summary = try JSONDecoder().decode(HostAPI.GoalSummary.self, from: Data(json.utf8))
        XCTAssertNil(summary.background); XCTAssertNil(summary.inBackground)
    }
}
