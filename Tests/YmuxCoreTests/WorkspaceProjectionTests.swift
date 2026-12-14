import XCTest
import Observation
@testable import YmuxCore

final class WorkspaceProjectionTests: XCTestCase {
    @MainActor private func coordinator() throws -> (Coordinator, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-projection-" + UUID().uuidString)
        return (try Coordinator(directory: root.appendingPathComponent("data")), root)
    }

    /// A post to an open goal changes its row's cell, not the placements the sidebar's
    /// sections read: the list isn't re-diffed for every post (step 6b; a remote host
    /// streaming posts made each one a full sidebar diff).
    @MainActor func testAPostToAnOpenGoalLeavesThePlacements() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var open = Goal(managerID: "m", title: "Open"); open.updatedAt = Date(timeIntervalSince1970: 1000)
        var done = Goal(managerID: "m", title: "Done"); done.status = "done"; done.completedAt = Date(timeIntervalSince1970: 2000)
        c.state.goals = [open, done]
        c.projection.applyIfStale()
        let placements = c.projection.placements
        var changed = false
        withObservationTracking { _ = c.projection.placements } onChange: { changed = true }
        c.state.goals![0].updatedAt = Date(); c.state.goals![0].unseenUpdateAt = Date()
        c.projection.applyIfStale()
        XCTAssertTrue(c.projection.goals[open.id]?.unseenUpdate == true, "the row's summary changed")
        XCTAssertEqual(c.projection.placements, placements)
        XCTAssertFalse(changed, "the sections weren't told to redraw")
        XCTAssertEqual(c.projection.placements[done.id]?.finishedAt, Date(timeIntervalSince1970: 2000), "a done goal keeps its finish time for the Done order")
    }

    /// The sidebar's Inbox and Scheduled goals counts come with the rebuild and change only
    /// when their numbers do, so their rows don't redraw for every change (`SidebarCounts`).
    @MainActor func testTheCountsFollowTheHostAndChangeOnlyWhenTheyDo() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var rebuilt = 0
        c.projection.addRebuildHandler { rebuilt += 1 }
        let goal = Goal(managerID: "m", title: "Open")
        c.state.goals = [goal]
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.inbox, InboxTally())
        XCTAssertEqual(rebuilt, 1)
        c.state.goals![0].humanActions = ["Check", "Merge"]
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.inbox, InboxTally(total: 2, byGoal: [goal.id: 2]))
        XCTAssertEqual(c.projection.inbox, c.view.inboxTally())

        var changed = false
        withObservationTracking { _ = c.projection.inbox; _ = c.projection.pendingTriggerCount } onChange: { changed = true }
        c.state.goals![0].title = "Renamed"
        c.projection.applyIfStale()
        XCTAssertFalse(changed, "a change that leaves the numbers doesn't redraw the rows")
        XCTAssertEqual(rebuilt, 3)

        let manifest = TriggerManifest(id: "file.lines", title: "Lines", description: "", params: [])
        c.triggerVersions = [TriggerVersion(manifest: manifest, script: "#!/bin/zsh\n", version: "v1", status: .pending, proposedAt: Date()),
                             TriggerVersion(manifest: manifest, script: "#!/bin/zsh\n", version: "v0", status: .approved, proposedAt: Date())]
        c.projection.applyIfStale()
        XCTAssertTrue(changed)
        XCTAssertEqual(c.projection.pendingTriggerCount, 1)
        c.triggerVersions[0].deleted = true
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.pendingTriggerCount, 0)
    }

    /// The sidebar row: a working icon only for goals the agents are working on, and an
    /// unread dot only where no count badge takes the right edge (#249).
    @MainActor func testRowMarksFollowGoalState() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        func goal(_ title: String, actions: [String] = [], workState: String = "agent", status: String = "active", unread: Bool = false, turn: Bool = false) -> String {
            var g = Goal(managerID: "m", title: title)
            g.status = status; g.workState = workState; g.humanActions = actions
            if unread { g.unseenUpdateAt = Date() }
            if turn {
                var s = Session(projectID: "p", title: title, workspace: root.path); s.activity = "Running"; s.activeTurn = "t"; s.coordinatorGoalID = g.id
                g.managerID = s.id; g.coordinatorGeneration = 1; s.manager = true; s.coordinatorGeneration = 1
                c.state.sessions.append(s)
            }
            c.state.goals = (c.state.goals ?? []) + [g]
            return g.id
        }
        let cases: [(id: String, phase: GoalPhase, running: Bool, dot: Bool)] = [
            (goal("working, nothing new", turn: true), .working, true, false),
            (goal("working, unread", unread: true, turn: true), .working, true, true),
            (goal("request, agent working", actions: ["Act"], workState: "human", turn: true), .needsYou, true, false),
            (goal("request, unread", actions: ["Act"], workState: "human", unread: true), .needsYou, false, false),
            (goal("waiting on something else, agent busy", workState: "external", turn: true), .waiting, false, false),
            (goal("waiting, unread", workState: "external", unread: true), .waiting, false, true),
            (goal("idle, unread", unread: true), .idle, false, true),
            (goal("idle"), .idle, false, false),
            (goal("snoozed, agent busy", status: "snoozed", turn: true), .snoozed, false, false),
        ]
        c.projection.applyIfStale()
        for item in cases {
            let summary = try XCTUnwrap(c.projection.goals[item.id])
            XCTAssertEqual(summary.phase, item.phase, summary.title)
            XCTAssertEqual(summary.showsRunning, item.running, summary.title)
            XCTAssertEqual(summary.showsUnreadDot, item.dot, summary.title)
        }
    }

    /// Random goal trees, sessions, requests and agent states: the projection's
    /// one-pass values always equal the coordinator's own functions.
    @MainActor func testProjectionMatchesCoordinatorAcrossRandomStates() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var rng = SystemRandomNumberGenerator()
        for round in 0..<150 {
            var goals: [Goal] = [], grouped: [String] = []
            for k in 0..<Int.random(in: 1...8, using: &rng) {
                var g = Goal(managerID: "m\(k % 3)", title: "Goal \(round).\(k)")
                g.status = ["active", "active", "snoozed", "done"].randomElement(using: &rng)!
                g.workState = ["agent", "human", "external", nil].randomElement(using: &rng)!
                g.humanActions = Bool.random(using: &rng) ? ["Act \(k)"] : []
                if !g.humanActions.isEmpty, Bool.random(using: &rng) { g.ledgerEntries = [GoalLedgerEntry(author: "M", authorID: g.managerID, kind: "message", body: "", actions: g.humanActions, createdAt: Date(timeIntervalSince1970: Double(Int.random(in: 0..<4, using: &rng))))] }
                if !goals.isEmpty, Bool.random(using: &rng) { g.parentGoalID = goals.randomElement(using: &rng)!.id }
                if Bool.random(using: &rng) { g.coordinatorGeneration = 1 }
                if Int.random(in: 0..<4, using: &rng) == 0 { var check = GoalCheck(condition: "c", method: "m", nextCheck: Date().addingTimeInterval(Double.random(in: -60...60, using: &rng))); check.requestedAt = Bool.random(using: &rng) ? Date() : nil; g.checks = [check] }
                g.reviewState = ["none", "sending", "unknown"].randomElement(using: &rng)!
                if Int.random(in: 0..<3, using: &rng) == 0 { grouped.append(g.id) }
                goals.append(g)
            }
            var sessions: [Session] = []
            for k in 0..<Int.random(in: 0...12, using: &rng) {
                var s = Session(projectID: "/p", title: "S\(k)", workspace: "/p", manager: k < 3)
                if k < 3 { s.id = "m\(k)" }
                s.goalID = Bool.random(using: &rng) ? goals.randomElement(using: &rng)!.id : nil
                if k < 3, Bool.random(using: &rng) { s.coordinatorGoalID = goals.randomElement(using: &rng)!.id }
                s.activity = ["Idle", "Running", "Unknown"].randomElement(using: &rng)!
                s.activeTurn = Bool.random(using: &rng) ? "t\(k)" : nil
                s.archived = Int.random(in: 0..<5, using: &rng) == 0
                sessions.append(s)
            }
            c.state.goals = goals; c.state.sessions = sessions
            c.state.goalGroups = [GoalGroup(name: "Followed", goals: grouped)]
            c.attention = sessions.filter { _ in Int.random(in: 0..<4, using: &rng) == 0 }.map { var item = Attention(id: UUID().uuidString, wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: $0.id, generation: 0); item.receivedAt = Date(timeIntervalSince1970: Double(Int.random(in: 0..<4, using: &rng))); return item }
            c.waitingSessionIDs = Set(sessions.filter { _ in Int.random(in: 0..<5, using: &rng) == 0 }.map(\.id))
            c.projection.applyIfStale()
            XCTAssertTrue(c.projection.matchesModel, "round \(round)")
            for goal in goals {
                XCTAssertEqual(c.projection.goals[goal.id]?.phase, c.phase(of: goal))
                XCTAssertEqual(c.projection.goals[goal.id]?.needsYouCount, c.needsYouCount(goal))
                XCTAssertEqual(c.projection.goals[goal.id]?.waitingSince, c.phase(of: goal) == .needsYou ? c.oldestRequestDate(goal) : nil)
            }
        }
    }

    /// Goals in a group and the subgoals shown under them stay in it whatever their
    /// phase; snoozed and done goals leave it (#373, as Starred did, #214).
    @MainActor func testGroupedGoalsKeepTheirSectionAcrossPhases() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var parent = Goal(managerID: "m", title: "Production issue")
        var child = Goal(managerID: "m", title: "Hotfix"); child.parentGoalID = parent.id
        var plain = Goal(managerID: "m", title: "Other")
        var starredChild = Goal(managerID: "m", title: "Starred subgoal"); starredChild.parentGoalID = plain.id
        var snoozed = Goal(managerID: "m", title: "Later"); snoozed.status = "snoozed"
        parent.workState = "human"; parent.humanActions = ["Decide"]
        c.state.goals = [parent, child, plain, starredChild, snoozed]
        let group = try c.createGoalGroup(named: "Production")
        for id in [parent.id, starredChild.id, snoozed.id] { try c.setGoalGroup(id, to: group.id) }
        c.projection.applyIfStale()
        XCTAssertTrue(c.projection.matchesModel)
        XCTAssertEqual(c.projection.goals[parent.id]?.grouped, true)
        XCTAssertEqual(c.projection.goals[parent.id]?.phase, .needsYou, "the row still shows its status")
        XCTAssertTrue(c.projection.inGroup(parent.id))
        XCTAssertTrue(c.projection.inGroup(child.id), "a subgoal stays under its parent")
        XCTAssertEqual(c.projection.shownGroupID(child.id), group.id)
        XCTAssertTrue(c.projection.inGroup(starredChild.id))
        XCTAssertFalse(c.projection.inGroup(plain.id))
        XCTAssertFalse(c.projection.inGroup(snoozed.id), "snoozing still moves a goal to Snoozed")

        // A group is the user's view: the goal's revision, which agents see, stays.
        let revision = c.state.goals![0].revision
        try c.setGoalGroup(parent.id, to: nil)
        XCTAssertEqual(c.state.goals![0].revision, revision)
        c.projection.applyIfStale()
        XCTAssertFalse(c.projection.inGroup(parent.id))
        XCTAssertFalse(c.projection.inGroup(child.id))

        try c.setGoalGroup(parent.id, to: group.id)
        c.state.goals![0].status = "done"
        c.projection.applyIfStale()
        XCTAssertFalse(c.projection.inGroup(parent.id), "a finished goal goes to Done")
        XCTAssertEqual(c.goalGroupID(ofKey: parent.id), group.id, "and keeps its group for when it's reopened")
    }

    /// Badges are shaded by how long each goal has waited for you, from its oldest
    /// open request: under an hour, under a day, older.
    @MainActor func testNeedsYouShadesFollowHowLongTheGoalWaited() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: "/p", title: "Manager", workspace: "/p", manager: true); manager.threadID = "t"
        c.state.sessions = [manager]
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var now = start
        c.projection.now = { now }
        func ask(_ goal: Goal, _ actions: [String], at seconds: Double) throws {
            let current = c.state.goals!.first { $0.id == goal.id }!
            _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": current.revision, "work_state": "human", "human_actions": actions], now: start.addingTimeInterval(seconds))
        }
        let goals = try (1...3).map { try c.updateGoal(managerID: manager.id, args: ["title": "G\($0)"]) }
        try ask(goals[0], ["Old"], at: 0)
        try ask(goals[1], ["Middle"], at: 7200)
        try ask(goals[2], ["New"], at: 86400 + 1800)
        func shades() -> [Int] {
            c.projection.applyIfStale()
            XCTAssertTrue(c.projection.matchesModel)
            return goals.map { c.projection.goals[$0.id]!.needsYouShade }
        }
        now = start.addingTimeInterval(86400 + 3000)
        XCTAssertEqual(shades(), [2, 1, 0])
        XCTAssertEqual(c.projection.goals[goals[0].id]?.waitingSince, start)

        // A newer request doesn't make a goal look fresh: it still waited since the first.
        try ask(goals[0], ["Old", "Newer"], at: 86400 + 2900)
        XCTAssertEqual(shades(), [2, 1, 0])

        // An agent's question counts from when it arrived.
        let quiet = try c.updateGoal(managerID: manager.id, args: ["title": "Quiet"])
        var worker = Session(projectID: "/p", title: "Worker", workspace: "/p"); worker.goalID = quiet.id
        c.state.sessions.append(worker)
        var question = Attention(id: "q", wireID: 1, method: "item/tool/requestUserInput", params: [:], sessionID: worker.id, generation: 0)
        question.receivedAt = start.addingTimeInterval(3000)
        c.attention = [question]
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.goals[quiet.id]?.needsYouShade, 2)

        // Time passing darkens a badge without any other change (the projection's clock rebuild).
        now = start.addingTimeInterval(86400 + 7200 + 60)
        c.state.receipts.append(ActionReceipt(sessionID: "s", operation: "probe", detail: ""))
        XCTAssertEqual(shades(), [2, 2, 1])

        // A subgoal's request shades its parent by the subgoal's wait too.
        let child = try c.updateGoal(managerID: manager.id, args: ["title": "Child", "parent_goal_id": goals[2].id])
        try ask(child, ["Child act"], at: 0)
        XCTAssertEqual(shades(), [2, 2, 2])
        try c.completeHumanAction(child.id, action: "Child act")
        XCTAssertEqual(shades(), [2, 2, 1])
        XCTAssertEqual(c.projection.goals[child.id]?.needsYouShade, 0, "nothing needs you there")
    }

    /// A goal that starts needing you goes to the bottom of Needs you; one already
    /// there stays put when another request arrives, one in a group keeps its place,
    /// and you can still drag it afterwards.
    @MainActor func testGoalsThatStartNeedingYouGoToTheBottom() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: "/p", title: "Manager", workspace: "/p", manager: true); manager.threadID = "t"
        c.state.sessions = [manager]
        func ask(_ id: String, _ actions: [String]) throws {
            let current = c.state.goals!.first { $0.id == id }!
            _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": id, "expected_revision": current.revision, "work_state": actions.isEmpty ? "agent" : "human", "human_actions": actions])
            c.projection.applyIfStale()
        }
        let ids = try ["A", "B", "C", "D"].map { try c.updateGoal(managerID: manager.id, args: ["title": $0]).id }
        let name = Dictionary(uniqueKeysWithValues: zip(ids, ["A", "B", "C", "D"]))
        func rows() -> [String] { c.projection.applyIfStale(); return c.projection.needsYouRows.map { name[$0] ?? $0 } }
        c.projection.applyIfStale()
        try ask(ids[2], ["c"]); try ask(ids[0], ["a"]); try ask(ids[1], ["b"])
        XCTAssertEqual(rows(), ["C", "A", "B"], "in the order they started needing you, not creation order")
        XCTAssertTrue(c.projection.matchesModel)

        // Another request on a goal already waiting doesn't move it.
        try ask(ids[2], ["c", "c2"])
        XCTAssertEqual(rows(), ["C", "A", "B"])

        // Answered, then back: it goes to the bottom again.
        try ask(ids[2], []); XCTAssertEqual(rows(), ["A", "B"])
        try ask(ids[2], ["c3"]); XCTAssertEqual(rows(), ["A", "B", "C"])

        // Dragging still works and is kept.
        XCTAssertTrue(try c.placeGoal(ids[2], relativeTo: ids[0], after: false, among: [ids[0], ids[1], ids[2]]))
        XCTAssertEqual(rows(), ["C", "A", "B"])

        // A goal in a group stays where it is in it, and the groups come first.
        try c.setGoalGroup(ids[3], to: try c.createGoalGroup(named: "Starred").id)
        try ask(ids[3], ["d"])
        XCTAssertEqual(rows(), ["D", "C", "A", "B"])
        XCTAssertEqual(c.orderedGoals.last?.id, ids[1], "the grouped goal wasn't moved to the bottom")
    }

    /// A subgoal that needs you is a row of its own under its parent, as the sidebar shows it.
    @MainActor func testNeedsYouRowsFollowTheOutline() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        var manager = Session(projectID: "/p", title: "Manager", workspace: "/p", manager: true); manager.threadID = "t"
        c.state.sessions = [manager]
        let parent = try c.updateGoal(managerID: manager.id, args: ["title": "Parent"])
        let other = try c.updateGoal(managerID: manager.id, args: ["title": "Other", "work_state": "human", "human_actions": ["o"]])
        let child = try c.updateGoal(managerID: manager.id, args: ["title": "Child", "parent_goal_id": parent.id, "work_state": "human", "human_actions": ["c"]])
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.needsYouRows, [parent.id, child.id, other.id])
    }

    /// Unrelated changes leave summaries untouched, so rows that show them don't redraw.
    @MainActor func testUnchangedSummariesAreNotReassigned() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals = [Goal(managerID: "m", title: "One"), Goal(managerID: "m", title: "Two")]
        c.projection.applyIfStale()
        var notified = 0
        withObservationTracking { _ = c.projection.goals } onChange: { notified += 1 }
        c.state.receipts.append(ActionReceipt(sessionID: "s", operation: "probe", detail: ""))
        c.projection.applyIfStale()
        XCTAssertEqual(notified, 0)
        c.state.goals?[0].title = "Renamed"
        c.projection.applyIfStale()
        XCTAssertEqual(notified, 1)
        XCTAssertEqual(c.projection.goals[c.state.goals![0].id]?.title, "Renamed")
    }
}
