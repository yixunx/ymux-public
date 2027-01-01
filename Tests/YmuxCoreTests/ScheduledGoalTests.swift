import XCTest
@testable import YmuxCore

/// #225: scheduled goals create a new goal at each scheduled time.
final class ScheduledGoalTests: XCTestCase {
    let low = ModelChoice(provider: .codex, model: "c1", effort: "low")
    var calendar: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/Los_Angeles")!; return c }()
    func date(_ text: String) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = calendar.timeZone; f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: text)!
    }

    @MainActor func testHostFormatsAndScheduleParsing() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let winter = try XCTUnwrap(Coordinator.parseScheduleTime("2026-12-29T05:04:07Z"))
        XCTAssertEqual(GoalRepeat.format(winter, .clock, cal), "00:04")
        XCTAssertEqual(GoalRepeat.format(winter, .watch, cal), "2026-12-29 00:04 EST")
        XCTAssertEqual(GoalRepeat.format(winter, .timestamp, cal), "2026-12-29 00:04:07")
        XCTAssertEqual(GoalRepeat.format(winter, .once, cal), "Tue 29 Dec 2026 at 00:04")
        let summer = try XCTUnwrap(Coordinator.parseScheduleTime("2026-07-01T01:02:03+01:00"))
        XCTAssertEqual(GoalRepeat.format(summer, .watch, cal), "2026-06-30 20:02 EDT")
        XCTAssertEqual(Coordinator.parseScheduleTime(Coordinator.localISO(winter)), winter)
        for separator in [" ", "T"] {
            let text = "2026-12-29" + separator + "05:04"
            let date = try XCTUnwrap(Coordinator.parseScheduleTime(text))
            XCTAssertEqual(GoalRepeat.format(date, .dateTime), "2026-12-29 05:04")
            XCTAssertEqual(Coordinator.parseScheduleTime(text + ":07"), date.addingTimeInterval(7))
        }
        XCTAssertNil(Coordinator.parseScheduleTime("2026-02-30 10:09"))
        XCTAssertEqual(GoalRepeat.format(Date(timeIntervalSince1970: 1e100), .clock), "unknown")
    }

    @MainActor func testInvalidPersistedScheduleIsLoggedAndSkipped() throws {
        let (c, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var bad = ScheduledGoal(schedule: .init(kind: .interval, start: Date(), everyMinutes: Int.max))
        bad.nextRun = Date().addingTimeInterval(-30)
        c.state.scheduledGoals = [bad]
        c.runDueScheduledGoals()
        XCTAssertFalse(try XCTUnwrap(c.scheduledGoals.first).enabled)
        XCTAssertNotNil(c.scheduledGoals.first?.lastError)
        XCTAssertTrue(try String(contentsOf: c.directory.appendingPathComponent("maintenance.log"), encoding: .utf8).contains(bad.id))
        _ = GoalRepeat(kind: .weekly, start: Date(), weekdays: [-1]).summary()
    }

    func testOccurrences() {
        // Once: only before its time.
        let once = GoalRepeat(kind: .once, start: date("2026-11-04 09:00"))
        XCTAssertEqual(once.occurrence(after: date("2026-11-03 12:00"), calendar: calendar), date("2026-11-04 09:00"))
        XCTAssertNil(once.occurrence(after: date("2026-11-04 09:00"), calendar: calendar))

        // Daily at start's time of day, from start's day, across the end of daylight saving time (Nov 1).
        let daily = GoalRepeat(kind: .daily, start: date("2026-10-30 09:00"))
        XCTAssertEqual(daily.occurrence(after: date("2026-10-01 00:00"), calendar: calendar), date("2026-10-30 09:00"))
        XCTAssertEqual(daily.occurrence(after: date("2026-10-31 09:00"), calendar: calendar), date("2026-11-01 09:00"))
        XCTAssertEqual(daily.occurrence(after: date("2026-11-01 09:00"), calendar: calendar), date("2026-11-02 09:00"))
        XCTAssertEqual(daily.occurrence(after: date("2026-11-02 08:59"), calendar: calendar), date("2026-11-02 09:00"))

        // Weekdays only: Friday 09:00 → Monday 09:00 (2026-11-06 is a Friday).
        let weekdays = GoalRepeat(kind: .weekly, start: date("2026-11-02 09:00"), weekdays: [1, 2, 3, 4, 5])
        XCTAssertEqual(weekdays.occurrence(after: date("2026-11-06 09:00"), calendar: calendar), date("2026-11-09 09:00"))
        XCTAssertEqual(weekdays.summary(calendar: calendar), "Every weekday at 09:00")
        let sunday = GoalRepeat(kind: .weekly, start: date("2026-11-02 18:30"), weekdays: [7])
        XCTAssertEqual(sunday.occurrence(after: date("2026-11-02 00:00"), calendar: calendar), date("2026-11-08 18:30"))

        // Interval: start, then every 90 minutes after it.
        let interval = GoalRepeat(kind: .interval, start: date("2026-11-03 08:00"), everyMinutes: 90)
        XCTAssertEqual(interval.occurrence(after: date("2026-11-03 07:00"), calendar: calendar), date("2026-11-03 08:00"))
        XCTAssertEqual(interval.occurrence(after: date("2026-11-03 08:00"), calendar: calendar), date("2026-11-03 09:30"))
        XCTAssertEqual(interval.occurrence(after: date("2026-11-03 12:10"), calendar: calendar), date("2026-11-03 12:30"))
        XCTAssertEqual(interval.summary(calendar: calendar), "Every 90 minutes, from Tue 3 Nov at 08:00")
    }

    func testTimestampTemplate() {
        let at = Date(timeIntervalSince1970: 1_793_000_000)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        XCTAssertEqual(ScheduledGoal.resolve("Daily triage {{timestamp}}", at: at), "Daily triage " + f.string(from: at))
        XCTAssertEqual(ScheduledGoal.resolve("No token", at: at), "No token")
    }

    @MainActor private func fixture() throws -> (Coordinator, URL, Project) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-scheduled-" + UUID().uuidString)
        for name in ["0_meta", "alpha"] { try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        c.state.settings.modelCatalog = ModelCapability.codex([["model": "c1", "supportedReasoningEfforts": [["reasoningEffort": "low"]]]])
        c.state.settings.allowedModels = [low]
        c.state.settings.metaProject = c.projects.first { $0.name == "0_meta" }!.id
        return (c, root, c.projects.first { $0.name == "alpha" }!)
    }

    @MainActor func testADueScheduleCreatesOneGoalAndMovesToItsNextTime() throws {
        var c: Coordinator!; let root: URL, alpha: Project
        (c, root, alpha) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .interval, start: now.addingTimeInterval(600), everyMinutes: 60))
        item.title = "Check the build {{timestamp}}"; item.detail = "Look at last night's build. Run {{timestamp}}."
        item.projectIDs = [alpha.id]; item.modelChoice = low
        let saved = try c.saveScheduledGoal(item, expectedRevision: nil, now: now)
        XCTAssertEqual(saved.revision, 1)
        XCTAssertEqual(saved.nextRun, GoalRepeat.wholeMinute(now.addingTimeInterval(600)))
        c.runDueScheduledGoals(now: now)
        XCTAssertEqual(c.state.goals ?? [], [], "nothing is due yet")

        // Three runs were missed (ymux was closed): one goal, then the next time after now.
        let later = saved.nextRun!.addingTimeInterval(3 * 3600 + 60)
        c.runDueScheduledGoals(now: later)
        let goals = c.state.goals ?? []
        XCTAssertEqual(goals.count, 1)
        let stamp = GoalRepeat.format(later, .timestamp)
        XCTAssertEqual(goals[0].title, "Check the build " + stamp)
        XCTAssertEqual(goals[0].detail, "Look at last night's build. Run \(stamp).")
        XCTAssertEqual(goals[0].projectIDs, [alpha.id]); XCTAssertEqual(goals[0].ownerModelChoice, low)
        XCTAssertEqual(goals[0].automaticOwner, true)
        var after = c.scheduledGoals[0]
        XCTAssertEqual(after.lastGoalID, goals[0].id); XCTAssertEqual(after.runCount, 1); XCTAssertEqual(after.lastRun, later)
        XCTAssertEqual(after.nextRun, saved.nextRun!.addingTimeInterval(4 * 3600))
        c.runDueScheduledGoals(now: later.addingTimeInterval(60))
        XCTAssertEqual(c.state.goals?.count, 1, "the same run doesn't create a second goal")

        // Saved: a restart keeps the schedule and its run state, and doesn't run it again.
        c.client.disconnect(); c = nil
        let restarted = try Coordinator(directory: root.appendingPathComponent("data"))
        defer { restarted.client.disconnect() }
        after = restarted.scheduledGoals[0]
        XCTAssertEqual(after.lastGoalID, goals[0].id); XCTAssertEqual(after.title, "Check the build {{timestamp}}")
        restarted.runDueScheduledGoals(now: later.addingTimeInterval(120))
        XCTAssertEqual(restarted.state.goals?.count, 1)
    }

    @MainActor func testAOneTimeScheduleTurnsOffAfterItsRunAndFailuresAreRecorded() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root); c.client.disconnect() }
        let now = Date()
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: now.addingTimeInterval(120)))
        item.title = "Write the release notes"; item.projectIDs = [alpha.id]
        let once = try c.saveScheduledGoal(item, expectedRevision: nil, now: now)
        c.runDueScheduledGoals(now: once.nextRun!)
        XCTAssertEqual(c.state.goals?.map(\.title), ["Write the release notes"])
        XCTAssertNil(c.state.goals?[0].ownerModelChoice, "no model chosen: the app default applies when the lead starts")
        XCTAssertEqual(c.scheduledGoals[0].enabled, false); XCTAssertNil(c.scheduledGoals[0].nextRun)

        // A goal ymux can't create (its project is gone) records why and keeps the schedule going.
        var daily = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: now.addingTimeInterval(120)))
        daily.title = "Daily"; daily.projectIDs = [alpha.id]
        let saved = try c.saveScheduledGoal(daily, expectedRevision: nil, now: now)
        // As if the project had been removed from the catalog since the schedule was saved.
        c.state.scheduledGoals![c.scheduledGoals.firstIndex { $0.id == saved.id }!].projectIDs = [alpha.path + "-removed"]
        c.runDueScheduledGoals(now: saved.nextRun!)
        let failed = c.scheduledGoals.first { $0.id == saved.id }!
        XCTAssertEqual(c.state.goals?.count, 1)
        XCTAssertTrue(failed.lastError?.contains("Couldn't create the goal") == true, failed.lastError ?? "")
        XCTAssertEqual(failed.nextRun, saved.nextRun!.addingTimeInterval(86400)); XCTAssertTrue(failed.enabled)
    }

    /// #227: Run Now creates the goal at once and leaves the schedule's timing alone.
    @MainActor func testRunNowCreatesTheGoalWithoutChangingTheSchedule() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root); c.client.disconnect() }
        let now = Date()
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: now.addingTimeInterval(3600)))
        item.title = "Triage {{timestamp}}"; item.detail = "Look at new issues."; item.projectIDs = [alpha.id]; item.modelChoice = low
        let saved = try c.saveScheduledGoal(item, expectedRevision: nil, now: now)
        let at = now.addingTimeInterval(30)
        let goal = try c.runScheduledGoalNow(saved.id, now: at)
        XCTAssertEqual(c.state.goals?.map(\.id), [goal.id])
        XCTAssertEqual(goal.title, "Triage " + GoalRepeat.format(at, .timestamp))
        XCTAssertEqual(goal.detail, "Look at new issues."); XCTAssertEqual(goal.projectIDs, [alpha.id]); XCTAssertEqual(goal.ownerModelChoice, low)
        var after = c.scheduledGoals[0]
        XCTAssertEqual(after.nextRun, saved.nextRun, "the next scheduled run doesn't move")
        XCTAssertTrue(after.enabled); XCTAssertEqual(after.revision, saved.revision)
        XCTAssertEqual(after.lastRun, at); XCTAssertEqual(after.lastGoalID, goal.id); XCTAssertEqual(after.runCount, 1)
        c.runDueScheduledGoals(now: at.addingTimeInterval(60))
        XCTAssertEqual(c.state.goals?.count, 1, "running it now isn't a due run")
        c.runDueScheduledGoals(now: saved.nextRun!)
        XCTAssertEqual(c.state.goals?.count, 2, "the scheduled run still happens")

        // A paused or finished one-time schedule can still run now, and stays off.
        var once = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: now.addingTimeInterval(-60)))
        once.title = "Paused"; once.projectIDs = [alpha.id]; once.enabled = false
        let paused = try c.saveScheduledGoal(once, expectedRevision: nil, now: now)
        try c.runScheduledGoalNow(paused.id, now: at)
        after = c.scheduledGoals.first { $0.id == paused.id }!
        XCTAssertFalse(after.enabled); XCTAssertNil(after.nextRun); XCTAssertEqual(after.runCount, 1)
        XCTAssertEqual(c.state.goals?.count, 3)

        // A goal that can't be created throws and leaves the schedule as it was.
        let index = c.scheduledGoals.firstIndex { $0.id == paused.id }!
        c.state.scheduledGoals![index].projectIDs = [alpha.path + "-removed"]
        let unchanged = c.scheduledGoals[index]
        XCTAssertThrowsError(try c.runScheduledGoalNow(paused.id, now: at.addingTimeInterval(60)))
        XCTAssertEqual(c.scheduledGoals[index], unchanged); XCTAssertEqual(c.state.goals?.count, 3)
        XCTAssertThrowsError(try c.runScheduledGoalNow(UUID().uuidString))
    }

    @MainActor func testSavingValidatesAndChecksTheRevision() throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root); c.client.disconnect() }
        let now = Date()
        func attempt(_ change: (inout ScheduledGoal) -> Void) -> String? {
            var item = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: now)); item.title = "Title"; item.projectIDs = [alpha.id]
            change(&item)
            do { try c.saveScheduledGoal(item, expectedRevision: nil, now: now); return nil } catch { return error.localizedDescription }
        }
        XCTAssertNotNil(attempt { $0.title = " " })
        XCTAssertNotNil(attempt { $0.title = String(repeating: "x", count: 190) + "{{timestamp}}" }, "the title is checked with the timestamp filled in")
        XCTAssertNotNil(attempt { $0.schedule = GoalRepeat(kind: .once, start: now.addingTimeInterval(-60)) })
        XCTAssertNil(attempt { $0.schedule = GoalRepeat(kind: .once, start: now.addingTimeInterval(-60)); $0.enabled = false }, "a paused one-time schedule can keep a past time")
        XCTAssertNotNil(attempt { $0.schedule = GoalRepeat(kind: .weekly, start: now, weekdays: []) })
        XCTAssertNotNil(attempt { $0.schedule = GoalRepeat(kind: .interval, start: now, everyMinutes: 4) })
        XCTAssertNotNil(attempt { $0.projectIDs = ["/nowhere"] })
        XCTAssertNotNil(attempt { $0.modelChoice = ModelChoice(provider: .codex, model: "missing", effort: "low") })
        XCTAssertEqual(c.scheduledGoals.count, 1)

        var item = c.scheduledGoals[0]
        item.title = "Renamed"
        XCTAssertThrowsError(try c.saveScheduledGoal(item, expectedRevision: 0, now: now))
        XCTAssertEqual(try c.saveScheduledGoal(item, expectedRevision: 1, now: now).revision, 2)
        XCTAssertThrowsError(try c.deleteScheduledGoal(item.id, expectedRevision: 1))
        try c.deleteScheduledGoal(item.id, expectedRevision: 2)
        XCTAssertNil(c.state.scheduledGoals)
    }

    @MainActor func testTheGoalManagerSchedulesGoalsAndLeadsCant() async throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root); c.client.disconnect() }
        var manager = Session(projectID: c.state.settings.metaProject, title: "Goal manager", workspace: root.path, manager: true); manager.threadID = "manager-thread"
        var lead = Session(projectID: alpha.id, title: "Lead", workspace: alpha.path, manager: true); lead.coordinatorGoalID = try c.createGoal(title: "Lead's goal", detail: "", projectIDs: [alpha.id]).id; lead.threadID = "lead-thread"
        c.state.sessions = [manager, lead]
        func call(_ session: Session, _ tool: String, _ args: Object) async -> (Bool, String) {
            let r = await c.executeTool(id: 1, params: ["threadId": session.threadID, "callId": UUID().uuidString, "tool": tool, "arguments": args])
            return (r["success"] as? Bool ?? false, (r["contentItems"] as? [Object])?.compactMap { $0["text"] as? String }.joined() ?? "")
        }
        func json(_ text: String) -> Object { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:] }
        let start = String(GoalRepeat.format(Date().addingTimeInterval(86400), .dateTime).prefix(10)) + "T09:00:00"
        var (ok, text) = await call(manager, "ymux_update_scheduled_goal", ["title": "Weekday triage {{timestamp}}", "description": "Triage new issues.", "project_ids": [alpha.id],
                                                                             "provider": "codex", "model": "c1", "effort": "low",
                                                                             "schedule": ["repeat": "weekly", "start": start, "weekdays": ["mon", "tue", "wed", "thu", "fri"]] as Object])
        XCTAssertTrue(ok, text)
        let created = json(text)
        XCTAssertEqual((created["schedule"] as? Object)?["summary"] as? String, "Every weekday at 09:00")
        XCTAssertNotNil(created["next_run"] as? String); XCTAssertNotNil(created["now"] as? String)
        XCTAssertEqual(c.scheduledGoals.first?.modelChoice, low)
        let id = string(created["schedule_id"])

        (ok, text) = await call(manager, "ymux_list_scheduled_goals", [:])
        XCTAssertTrue(ok, text); XCTAssertEqual((json(text)["scheduled_goals"] as? [Object])?.count, 1)
        // Run now (#227): creates the goal, leaves the schedule's revision and next run, and can't be mixed with changes.
        let nextRun = c.scheduledGoals[0].nextRun
        (ok, text) = await call(manager, "ymux_update_scheduled_goal", ["schedule_id": id, "run_now": true, "title": "Changed"])
        XCTAssertFalse(ok, text)
        let goalsBefore = c.state.goals?.count ?? 0
        (ok, text) = await call(manager, "ymux_update_scheduled_goal", ["schedule_id": id, "run_now": true])
        XCTAssertTrue(ok, text)
        let ran = json(text)
        XCTAssertEqual(c.state.goals?.count, goalsBefore + 1)
        XCTAssertEqual(string(ran["created_goal_id"]), c.state.goals?.last?.id); XCTAssertEqual(ran["runs"] as? Int, 1)
        XCTAssertEqual(c.scheduledGoals[0].revision, 1); XCTAssertEqual(c.scheduledGoals[0].nextRun, nextRun)
        XCTAssertTrue(c.state.goals?.last?.title.hasPrefix("Weekday triage 20") == true)
        (ok, text) = await call(manager, "ymux_update_scheduled_goal", ["schedule_id": id, "expected_revision": 0, "enabled": false])
        XCTAssertFalse(ok, "a stale revision is refused")
        (ok, text) = await call(manager, "ymux_update_scheduled_goal", ["schedule_id": id, "expected_revision": 1, "enabled": false, "provider": "default"])
        XCTAssertTrue(ok, text)
        XCTAssertEqual(c.scheduledGoals[0].enabled, false); XCTAssertNil(c.scheduledGoals[0].nextRun); XCTAssertNil(c.scheduledGoals[0].modelChoice)
        XCTAssertEqual(c.scheduledGoals[0].title, "Weekday triage {{timestamp}}", "omitted fields keep their values")

        // A goal's lead neither sees nor can use them.
        XCTAssertFalse(Coordinator.dynamicTools(for: lead).contains { string($0["name"]) == "ymux_update_scheduled_goal" })
        XCTAssertTrue(Coordinator.dynamicTools(for: manager).contains { string($0["name"]) == "ymux_update_scheduled_goal" })
        (ok, text) = await call(lead, "ymux_list_scheduled_goals", [:])
        XCTAssertFalse(ok)

        (ok, text) = await call(manager, "ymux_update_scheduled_goal", ["schedule_id": id, "expected_revision": 2, "delete": true])
        XCTAssertTrue(ok, text); XCTAssertTrue(c.scheduledGoals.isEmpty)
        XCTAssertTrue(Coordinator.managerInstructions.contains("ymux_update_scheduled_goal"))
    }

    /// A Codex thread keeps the tools it started with, so a goal manager from before
    /// #225 is told how to get them instead of trying a tool it lacks.
    @MainActor func testAnOlderCodexGoalManagerIsToldHowToGetTheTools() {
        var manager = Session(projectID: "/meta", title: "Goal manager", workspace: "/meta", manager: true)
        manager.reviewToolRevision = 2
        let note = "aren't among your tools"
        XCTAssertTrue(Coordinator.instructions(for: manager).contains(note))
        manager.reviewToolRevision = Coordinator.reviewToolRevision
        XCTAssertFalse(Coordinator.instructions(for: manager).contains(note))
        XCTAssertTrue(Coordinator.instructions(for: manager).contains("ymux_update_scheduled_goal"))
        manager.reviewToolRevision = nil; manager.modelChoice = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "low")
        XCTAssertFalse(Coordinator.instructions(for: manager).contains(note), "Claude registers the current tools on every start")
    }

    /// The app's maintenance loop runs due schedules without being asked.
    @MainActor func testMaintenanceRunsDueSchedules() async throws {
        let (c, root, alpha) = try fixture(); defer { try? FileManager.default.removeItem(at: root); c.stopMaintenance(); c.client.disconnect() }
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: Date().addingTimeInterval(60)))
        item.title = "From the loop"; item.projectIDs = [alpha.id]
        try c.saveScheduledGoal(item, expectedRevision: nil)
        c.state.scheduledGoals![0].nextRun = Date().addingTimeInterval(-1)
        c.startMaintenance()
        for _ in 0..<40 where (c.state.goals ?? []).isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(c.state.goals?.map(\.title), ["From the loop"])
    }
}
