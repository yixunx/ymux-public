import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #284's busy signal, as #295 uses it: a background goal (#279) whose agents are busy (one is
/// in a turn, a stopped one still has background tasks, or ymux holds work for one that hasn't
/// reached it: a stopped worker's report for the lead, a message for a worker) stays in the
/// Background section. Its row shows the running indicator and Background's header counts it;
/// neither changes where it's listed. It shows no unread dot there.
final class BackgroundGoalBusyTests: XCTestCase {
    /// The reported setup: a standing background goal with an `issue_watch` check and an
    /// automatic lead waiting on it, which delegates to workers.
    @MainActor private func fixture() throws -> (c: Coordinator, goal: String, lead: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-background-busy-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true)
        lead.threadID = "lead-thread"
        var goal = Goal(managerID: lead.id, title: "Address ymux issues")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"; goal.background = true
        goal.coordinatorGeneration = 1; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        c.state.sessions = [lead]; c.state.goals = [goal]
        c.ghExecutable = "/nonexistent/gh"
        let check: Object = ["condition": "New ymux issues", "check_method": "gh issue list", "issue_watch": ["repo": "o/r"],
                             "next_check_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(86400))]
        _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision,
                                                       "work_state": "external", "external_checks": [check]], automaticOwner: true)
        settle(c, goal.id)
        return (c, goal.id, lead.id)
    }
    /// The lead has taken every update ymux had for it.
    @MainActor private func settle(_ c: Coordinator, _ goal: String) {
        let i = c.state.goals!.firstIndex { $0.id == goal }!
        c.state.goals![i].reviewState = "none"
        for j in (c.state.goals![i].reviewEvents ?? []).indices { c.state.goals![i].reviewEvents![j].delivery = "consumed" }
    }
    @MainActor @discardableResult private func worker(_ c: Coordinator, goal: String, lead: String, running: Bool) -> String {
        var s = Session(projectID: c.state.sessions[0].projectID, title: "Worker for #283", workspace: c.state.sessions[0].workspace)
        s.parentID = lead; s.goalID = goal; s.threadID = "worker-thread-" + UUID().uuidString
        if running { s.activeTurn = "turn-1"; s.activity = "Running" }
        c.state.sessions.append(s)
        return s.id
    }
    @MainActor private func index(_ c: Coordinator, _ id: String) -> Int { c.state.sessions.firstIndex { $0.id == id }! }
    @MainActor private func hosts(_ c: Coordinator) -> [MergedSidebar.Host] {
        c.projection.applyIfStale()
        XCTAssertTrue(c.projection.matchesModel, "the sidebar's summaries match the coordinator's own functions")
        return [MergedSidebar.Host(c.projection, id: nil)]
    }
    /// Whether the sidebar lists the goal in Background. A top-level goal is listed in
    /// exactly one place; a subgoal follows its parent.
    @MainActor private func inBackground(_ c: Coordinator, _ goal: String) -> Bool {
        let sidebar = hosts(c), listed = c.projection.inBackground(goal)
        if c.state.goals!.first(where: { $0.id == goal })!.parentGoalID == nil {
            XCTAssertEqual(MergedSidebar.background(sidebar).map(\.id).contains(goal), listed)
            XCTAssertNotEqual(MergedSidebar.statusSections(sidebar).contains { $0.nodes.map(\.id).contains(goal) }, listed, "listed in exactly one place")
        }
        // The iPhone and remote Macs read the same answer from the host API.
        XCTAssertEqual(HostService(model: c, hostName: "test", ymuxVersion: "9.9.9").summaries()[goal]?.inBackground, listed)
        return listed
    }
    @MainActor private func phase(_ c: Coordinator, _ goal: String) -> GoalPhase { hosts(c).first!.projection.goals[goal]!.phase }
    /// Whether the goal is in Background and shown as busy there: its row's running indicator,
    /// the host API's `busy`, and Background's header count. It's in Background either way.
    @MainActor private func busyInBackground(_ c: Coordinator, _ goal: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        XCTAssertTrue(inBackground(c, goal), "a background goal stays in Background while it works", file: file, line: line)
        let summary = c.projection.goals[goal]!
        XCTAssertEqual(summary.showsRunning, summary.busy, "the row's running indicator follows busy", file: file, line: line)
        XCTAssertTrue(summary.quietInBackground, "no unread dot in Background", file: file, line: line)
        let root = c.state.goals!.first { $0.id == goal }!.parentGoalID == nil
        if root { XCTAssertEqual(MergedSidebar.backgroundRunning(hosts(c)), summary.busy ? 1 : 0, "the header counts it", file: file, line: line) }
        XCTAssertEqual(HostService(model: c, hostName: "test", ymuxVersion: "9.9.9").summaries()[goal]?.busy, summary.busy, file: file, line: line)
        return summary.busy
    }

    /// The reported case: the worker ended its turn while its UI test run went on in the
    /// background, and the lead is idle waiting for it. The goal stays in Background, running.
    @MainActor func testAStoppedWorkerWithBackgroundTasksKeepsTheGoalInBackgroundRunning() throws {
        let (c, goal, lead) = try fixture()
        c.state.goals![0].workState = "agent"
        XCTAssertFalse(busyInBackground(c, goal), "waiting on its issue watch: in Background, idle")
        XCTAssertEqual(phase(c, goal), .waiting)

        let w = worker(c, goal: goal, lead: lead, running: false)
        c.claudeBackgroundTasks[w] = ["Run full UI test suite on fresh fixture"]
        c.state.goals![0].unseenUpdateAt = Date()
        XCTAssertTrue(busyInBackground(c, goal))
        XCTAssertEqual(phase(c, goal), .waiting, "its phase still follows its check")
        XCTAssertNil(MergedSidebar.statusSections(hosts(c)).first { $0.phase == .waiting }, "not under Waiting")
        XCTAssertFalse(c.projection.goals[goal]!.showsUnreadDot, "a goal in Background shows no unread dot, also while it works")

        // The lead has a background watcher of its own: the same.
        c.claudeBackgroundTasks[w] = nil; c.claudeBackgroundTasks[lead] = ["Watch CI"]
        XCTAssertTrue(busyInBackground(c, goal))
        c.claudeBackgroundTasks[lead] = nil
        XCTAssertFalse(busyInBackground(c, goal), "nothing left running: still in Background, no longer counted")
    }

    /// Any turn keeps it busy in Background: a worker's while the lead waits externally, and the
    /// lead's own (its phase is Working then), including one waiting for its workers' reports.
    @MainActor func testAnyTurnShowsTheGoalRunningInBackground() throws {
        let (c, goal, lead) = try fixture()
        XCTAssertEqual(c.state.goals![0].workState, "external")
        let w = worker(c, goal: goal, lead: lead, running: true)
        XCTAssertTrue(busyInBackground(c, goal))
        c.state.sessions[index(c, w)].activeTurn = nil; c.state.sessions[index(c, w)].activity = "Idle"
        XCTAssertFalse(busyInBackground(c, goal))

        c.state.goals![0].workState = "agent"; c.state.goals![0].checks = []
        c.state.sessions[index(c, lead)].activeTurn = "lead-turn"; c.state.sessions[index(c, lead)].activity = "Running"
        c.waitingSessionIDs = [lead]
        XCTAssertEqual(phase(c, goal), .working)
        XCTAssertTrue(busyInBackground(c, goal), "a working goal stays in Background (#295)")
        XCTAssertNil(MergedSidebar.statusSections(hosts(c)).first { $0.phase == .working })
        c.waitingSessionIDs = []; c.state.sessions[index(c, lead)].activeTurn = nil; c.state.sessions[index(c, lead)].activity = "Idle"
        XCTAssertFalse(busyInBackground(c, goal))
    }

    /// A worker's finished turn isn't reported until the lead's next turn takes it: busy in
    /// between, and idle once the lead has it and stops. A failed worker's report goes to its
    /// lead too, so it's no problem of the goal's (#295).
    @MainActor func testAWorkersReportKeepsTheGoalBusyUntilTheLeadHasIt() throws {
        for status in ["completed", "failed"] {
            let (c, goal, lead) = try fixture()
            let w = worker(c, goal: goal, lead: lead, running: true)
            c.recordCompletion(sessionID: w, turn: ["id": "turn-1", "status": status, "items": [["type": "agentMessage", "text": "Done; see PR."]]])
            c.state.sessions[index(c, w)].activeTurn = nil; c.state.sessions[index(c, w)].activity = "Idle"
            XCTAssertEqual(c.state.goals![0].reviewState, "pending", status)
            XCTAssertTrue(busyInBackground(c, goal), "\(status): its report hasn't reached the lead")

            c.state.goals![0].reviewState = "sending"
            XCTAssertTrue(busyInBackground(c, goal), status)
            settle(c, goal)
            c.state.sessions[index(c, lead)].activeTurn = "lead-turn"; c.state.sessions[index(c, lead)].activity = "Running"
            XCTAssertTrue(busyInBackground(c, goal), status)
            c.state.sessions[index(c, lead)].activeTurn = nil; c.state.sessions[index(c, lead)].activity = "Idle"
            c.reconcileBackgroundGoals()
            XCTAssertFalse(busyInBackground(c, goal), "\(status): reported and idle")
            XCTAssertNil(c.state.goals![0].backgroundProblems, "\(status): the lead has the worker's report")
        }
    }

    /// A message that hasn't reached a worker yet, e.g. its next assignment, makes the goal busy.
    @MainActor func testAnUndeliveredMessageToAWorkerMakesTheGoalBusy() throws {
        let (c, goal, lead) = try fixture()
        let w = worker(c, goal: goal, lead: lead, running: false)
        _ = try c.sendMessage(from: lead, to: w, text: "Next: run the UI suite again on a clean fixture.")
        XCTAssertTrue(busyInBackground(c, goal))
        for i in (c.state.supervisorUpdates ?? []).indices { c.state.supervisorUpdates![i].delivery = "delivered" }
        XCTAssertFalse(busyInBackground(c, goal))
    }

    /// What doesn't make it busy: an archived worker's leftovers, an update whose delivery is in
    /// doubt (that's a problem for the user instead, see BackgroundGoalProblemsTests), and
    /// updates for a goal with no lead to take them.
    @MainActor func testWhatDoesntMakeTheGoalBusy() throws {
        let (c, goal, lead) = try fixture()
        let w = worker(c, goal: goal, lead: lead, running: false)
        c.claudeBackgroundTasks[w] = ["Left behind"]
        _ = try c.sendMessage(from: lead, to: w, text: "One more thing.")
        c.state.sessions[index(c, w)].archived = true
        XCTAssertFalse(busyInBackground(c, goal), "an archived worker isn't working on the goal")

        c.state.goals![0].reviewState = "unknown"
        XCTAssertFalse(c.view.goalIsBusy(c.state.goals![0]), "an uncertain delivery waits for the user, not an agent")

        c.state.goals![0].reviewState = "pending"
        XCTAssertTrue(busyInBackground(c, goal))
        c.state.sessions[index(c, lead)].archived = true
        XCTAssertFalse(busyInBackground(c, goal), "no lead: nothing would deliver it")
    }

    /// A subgoal's busy worker makes the family busy; it stays in Background with its parent,
    /// and the header counts the family once.
    @MainActor func testASubgoalsWorkerMakesTheFamilyBusyAndCountsOnce() throws {
        let (c, goal, lead) = try fixture()
        var child = Goal(managerID: lead, title: "Fix #283"); child.parentGoalID = goal
        c.state.goals!.append(child)
        XCTAssertFalse(busyInBackground(c, goal)); XCTAssertFalse(busyInBackground(c, child.id))
        let w = worker(c, goal: child.id, lead: lead, running: false)
        c.claudeBackgroundTasks[w] = ["Run full UI test suite"]
        XCTAssertTrue(busyInBackground(c, goal)); XCTAssertTrue(busyInBackground(c, child.id))
        XCTAssertEqual(MergedSidebar.background(hosts(c)).map(\.id), [goal], "the subgoal is under its parent")
        c.claudeBackgroundTasks[w] = nil
        XCTAssertFalse(busyInBackground(c, goal)); XCTAssertFalse(busyInBackground(c, child.id))
    }

    /// Background's header counts its top-level goals at work, whatever their phase; a goal
    /// outside Background (it needs you) isn't counted.
    @MainActor func testTheHeaderCountsTheGoalsAtWork() throws {
        let (c, goal, lead) = try fixture()
        let project = c.state.sessions[0].projectID
        func add(_ title: String, turn: Bool) -> String {
            var s = Session(projectID: project, title: "Lead " + title, workspace: c.state.sessions[0].workspace, manager: true)
            s.threadID = "t-" + title
            var g = Goal(managerID: s.id, title: title); g.background = true; g.projectIDs = [project]; g.workState = "agent"; g.automaticOwner = true
            g.coordinatorGeneration = 1; s.coordinatorGoalID = g.id; s.coordinatorGeneration = 1
            if turn { s.activeTurn = "turn"; s.activity = "Running" }
            c.state.sessions.append(s); c.state.goals!.append(g)
            return g.id
        }
        let scan = add("CVE scan", turn: true), digest = add("Digest", turn: false), review = add("Review", turn: true)
        let i = c.state.goals!.firstIndex { $0.id == review }!
        c.state.goals![i].workState = "human"; c.state.goals![i].humanActions = ["Approve"]
        _ = worker(c, goal: goal, lead: lead, running: true)
        let sidebar = hosts(c)
        XCTAssertEqual(Set(MergedSidebar.background(sidebar).map(\.id)), [goal, scan, digest])
        XCTAssertEqual(MergedSidebar.backgroundRunning(sidebar), 2, "the scan's lead and the watch goal's worker; not the goal that needs you")
        XCTAssertEqual(MergedSidebar.statusSections(sidebar).first { $0.phase == .needsYou }?.nodes.map(\.id), [review])
    }
}
