import XCTest
@testable import YmuxCore

/// A lead inside `ymux_wait_for_updates` must still hear about what reaches it only
/// as a review event: a subgoal's change and a due check.
final class WaitGoalEventTests: XCTestCase {
    private var peers: [WebSocketFixture] = []
    @MainActor private func fixture() async throws -> (Coordinator, URL, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-wait-events-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"; owner.activity = "Running"; owner.activeTurn = "owner-turn"
        var goal = Goal(managerID: owner.id, title: "Work")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        c.state.sessions = [owner]; c.state.goals = [goal]
        let peer = try WebSocketFixture(); peers.append(peer)
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        return (c, root, goal.id, owner.id)
    }
    @MainActor private func startWait(_ c: Coordinator, _ id: String, timeout: Double = 30) async throws -> Task<Object, Never> {
        let wait = Task { await c.waitForInbox(id, timeout: timeout) }
        for _ in 0..<400 where !c.waitingSessionIDs.contains(id) { try await Task.sleep(for: .milliseconds(5)) }
        return wait
    }
    private func events(_ result: Object) -> [String] {
        (result["goals"] as? [Object])?.flatMap { $0["unconsumed_review_events"] as? [String] ?? [] } ?? []
    }

    @MainActor func testASubgoalChangeEndsTheParentLeadsWaitOnce() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.cancelInboxWaits(reason: "done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var childOwner = Session(projectID: c.state.sessions[0].projectID, title: "Child owner", workspace: c.state.sessions[0].workspace, manager: true)
        childOwner.threadID = "child-thread"; childOwner.activity = "Running"; childOwner.activeTurn = "child-turn"
        var child = Goal(managerID: childOwner.id, title: "Child")
        child.parentGoalID = id; child.projectIDs = c.state.goals![0].projectIDs; child.workState = "agent"
        child.automaticOwner = true; child.coordinatorGeneration = 1; childOwner.coordinatorGoalID = child.id; childOwner.coordinatorGeneration = 1
        c.state.sessions.append(childOwner); c.state.goals?.append(child)

        let wait = try await startWait(c, owner)
        XCTAssertTrue(c.waitingSessionIDs.contains(owner))
        c.releaseWaitsForGoalEvents()
        XCTAssertTrue(c.waitingSessionIDs.contains(owner), "Nothing has happened yet")
        let current = c.state.goals!.first { $0.id == child.id }!
        _ = try c.updateGoal(managerID: childOwner.id, args: ["goal_id": child.id, "expected_revision": current.revision, "ledger_message": "Subgoal finished its work"])
        c.releaseWaitsForGoalEvents()
        let result = await wait.value
        XCTAssertEqual(result["reason"] as? String, Coordinator.goalEventsReason)
        XCTAssertEqual(events(result), ["Subgoal updated: Child"])
        XCTAssertFalse(c.waitingSessionIDs.contains(owner))

        // Having seen the event, the lead can wait again without spinning.
        let again = try await startWait(c, owner, timeout: 0.2)
        XCTAssertTrue(c.waitingSessionIDs.contains(owner))
        c.releaseWaitsForGoalEvents()
        XCTAssertTrue(c.waitingSessionIDs.contains(owner))
        let second = await again.value
        XCTAssertEqual(second["reason"] as? String, "timeout")
    }

    @MainActor func testADueCheckEndsTheLeadsOwnWait() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.cancelInboxWaits(reason: "done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let now = Date()
        c.state.goals?[0].workState = "external"
        c.state.goals?[0].checks = [GoalCheck(condition: "Job finished", method: "Read job status", nextCheck: now.addingTimeInterval(-10))]
        _ = id

        // Running, the lead's own turn still holds the check, and it reads it at its next step.
        try c.reconcileGoals(now: now)
        XCTAssertNil(c.state.goals![0].checks[0].requestedAt)
        XCTAssertEqual(c.dueCheckBlockers(c.state.goals![0]).map(\.title), ["Owner"])

        let wait = try await startWait(c, owner)
        XCTAssertTrue(c.dueCheckBlockers(c.state.goals![0]).isEmpty)
        try c.reconcileGoals(now: now)
        XCTAssertEqual(c.state.goals![0].checks[0].requestedAt, now)
        c.releaseWaitsForGoalEvents()
        let result = await wait.value
        XCTAssertEqual(result["reason"] as? String, Coordinator.goalEventsReason)
        XCTAssertEqual(events(result), ["An external condition is due for checking"])
    }

    @MainActor func testAnEventQueuedBeforeTheWaitReturnsAtOnceAndAReadCountsAsSeen() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.cancelInboxWaits(reason: "done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        c.queueGoalReview(id, reason: "Queued while the lead was writing its wait call", evidence: true)
        let result = await c.waitForInbox(owner, timeout: 30)
        XCTAssertEqual(result["reason"] as? String, Coordinator.goalEventsReason)
        XCTAssertEqual(events(result), ["Queued while the lead was writing its wait call"])

        c.queueGoalReview(id, reason: "Read through the inbox", evidence: true)
        let read = await c.executeTool(id: "read-1", params: ["threadId": "owner-thread", "callId": "read-1", "tool": "ymux_read_inbox", "arguments": [:] as Object])
        XCTAssertEqual(read["success"] as? Bool, true)
        let again = await c.waitForInbox(owner, timeout: 0.1)
        XCTAssertEqual(again["reason"] as? String, "timeout")
    }

    /// A report says a session stopped, and carries what it last said.
    @MainActor func testAReportCarriesTheFinalReplyAndWhatYmuxKnows() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: c.state.sessions[0].workspace)
        worker.parentID = owner; worker.goalID = id; worker.threadID = "w"; c.state.sessions.append(worker)
        c.claudeBackgroundTasks[worker.id] = ["sleep 60"]
        c.recordCompletion(sessionID: worker.id, turn: ["id": "t1", "status": "completed", "items": [["type": "agentMessage", "text": "Not finished: waiting for the build"]]])
        var report = try XCTUnwrap(c.state.supervisorUpdates?.last)
        XCTAssertEqual(report.kind, "Turn ended")
        XCTAssertTrue(report.detail.hasPrefix("Not finished: waiting for the build"))
        XCTAssertTrue(report.detail.contains("1 background task(s) running"))
        c.claudeBackgroundTasks[worker.id] = nil
        c.recordCompletion(sessionID: worker.id, turn: ["id": "t2", "status": "failed", "items": [["type": "agentMessage", "text": "Crashed"]]])
        report = try XCTUnwrap(c.state.supervisorUpdates?.last { $0.sourceID == worker.id })
        XCTAssertEqual(report.kind, "Turn failed")
        XCTAssertEqual(report.detail, "Crashed")
    }

    /// A worker stopped with a background command resumes by itself, so the goal has
    /// work under way: asking the lead for a next step only makes it chase the worker.
    @MainActor func testBackgroundWorkCountsAsANextStep() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: c.state.sessions[0].workspace)
        worker.parentID = owner; worker.goalID = id; worker.threadID = "w"; worker.activity = "Idle"; c.state.sessions.append(worker)
        c.claudeBackgroundTasks[worker.id] = ["./build.sh"]
        try c.reconcileGoals()
        XCTAssertFalse(c.state.goals![0].repairRequested)
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        c.claudeBackgroundTasks[worker.id] = nil
        try c.reconcileGoals()
        XCTAssertTrue(c.state.goals![0].repairRequested, "Nothing under way and no next step")
    }

    /// An owner hears about its goal's workers through a review; anything no review
    /// would bring starts a turn itself.
    @MainActor func testAStoppedWorkerStartsATurnOnlyWhenNoReviewBringsItsReport() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        let later = Date().addingTimeInterval(Coordinator.idleMailGrace + 1)
        var inGoal = Session(projectID: c.state.sessions[0].projectID, title: "In goal", workspace: c.state.sessions[0].workspace)
        inGoal.parentID = owner; inGoal.goalID = id; inGoal.threadID = "in-goal"; c.state.sessions.append(inGoal)
        c.recordCompletion(sessionID: inGoal.id, turn: ["id": "t1", "status": "completed", "items": [["type": "agentMessage", "text": "Goal result"]]])
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty, "Its goal's review brings this one")
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")

        var noGoal = Session(projectID: c.state.sessions[0].projectID, title: "No goal", workspace: c.state.sessions[0].workspace)
        noGoal.parentID = owner; noGoal.threadID = "no-goal"; c.state.sessions.append(noGoal)
        c.recordCompletion(sessionID: noGoal.id, turn: ["id": "t2", "status": "completed", "items": [["type": "agentMessage", "text": "Result with no goal"]]])
        await c.deliverIdleMail(now: later)
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start"])
        let intent = c.state.sessions[0].intent
        XCTAssertTrue(intent.contains("Result with no goal") && intent.contains("[Turn ended: its final reply]"))
        XCTAssertFalse(intent.contains("Goal result"))
    }

    @MainActor func testASubordinateManagerHearsItsGoalsWorker() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var sub = Session(projectID: c.state.sessions[0].projectID, title: "Submanager", workspace: c.state.sessions[0].workspace, manager: true)
        sub.parentID = owner; sub.goalID = id; sub.threadID = "sub"
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Its worker", workspace: c.state.sessions[0].workspace)
        worker.parentID = sub.id; worker.goalID = id; worker.threadID = "its-worker"
        c.state.sessions += [sub, worker]
        c.recordCompletion(sessionID: worker.id, turn: ["id": "t", "status": "completed", "items": [["type": "agentMessage", "text": "Sub result"]]])
        await c.deliverIdleMail(now: Date().addingTimeInterval(Coordinator.idleMailGrace + 1))
        XCTAssertEqual(c.state.receipts.map(\.sessionID), [sub.id])
        XCTAssertTrue(c.state.sessions.first { $0.id == sub.id }!.intent.contains("Sub result"))
    }

    @MainActor func testQuitDoesNotCountASessionThatIsOnlyWaiting() async throws {
        let (c, root, _, owner) = try await fixture(); defer { c.cancelInboxWaits(reason: "done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(c.sessionsWorkingForQuit.map(\.id), [owner])
        let wait = try await startWait(c, owner)
        XCTAssertTrue(c.sessionsWorkingForQuit.isEmpty)
        c.cancelInboxWaits(reason: "done"); _ = await wait.value
    }

    @MainActor func testNewSessionsAreToldToEndTheirTurnAndDontGetTheWaitTool() async throws {
        var worker = Session(projectID: "p", title: "W", workspace: "/tmp")
        worker.modelChoice = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "medium")
        let claude = Coordinator.instructions(for: worker)
        XCTAssertTrue(claude.contains("end your turn, and say in your final reply"))
        XCTAssertTrue(claude.contains("Claude Code starts a new turn when it finishes"))
        worker.modelChoice = ModelChoice(provider: .codex, model: "gpt-6-luna", effort: "high")
        XCTAssertTrue(Coordinator.instructions(for: worker).contains("Stay in your turn for your own commands"))
        let top = Session(projectID: "p", title: "M", workspace: "/tmp", manager: true)
        var lead = top; lead.coordinatorGoalID = "goal"; lead.coordinatorGeneration = 1
        for session in [worker, top, lead] {
            let names = Coordinator.dynamicTools(for: session).map { string($0["name"]) }
            XCTAssertTrue(names.contains("ymux_read_inbox") && names.contains("ymux_send_message"))
            XCTAssertFalse(names.contains("ymux_wait_for_updates"))
            XCTAssertFalse(Coordinator.instructions(for: session).contains("ymux_wait_for_updates"))
            XCTAssertFalse(jsonText(Coordinator.dynamicTools(for: session)).contains("ymux_wait_for_updates"))
        }

        // A Codex thread keeps its tool list from its creation, so an old one can still call it.
        let (c, root, _, _) = try await fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let response = await c.executeTool(id: "old", params: ["threadId": "owner-thread", "callId": "old-wait", "tool": "ymux_wait_for_updates", "arguments": ["timeout_seconds": 1] as Object])
        XCTAssertEqual(response["success"] as? Bool, true)
        var oldWorker = Session(projectID: c.state.sessions[0].projectID, title: "Old worker", workspace: c.state.sessions[0].workspace)
        oldWorker.threadID = "old-worker-thread"; c.state.sessions.append(oldWorker)
        let fromWorker = await c.executeTool(id: "old", params: ["threadId": "old-worker-thread", "callId": "old-worker-wait", "tool": "ymux_wait_for_updates", "arguments": ["timeout_seconds": 1] as Object])
        XCTAssertEqual(fromWorker["success"] as? Bool, true, "\(fromWorker)")
        let managerTool = await c.executeTool(id: "old", params: ["threadId": "old-worker-thread", "callId": "worker-start", "tool": "ymux_list_goals", "arguments": [:] as Object])
        XCTAssertEqual(managerTool["success"] as? Bool, false, "Workers still can't use manager tools")
    }

    @MainActor func testAWorkerResultArrivesWithItsEventAndDoesNotEndTheWaitTwice() async throws {
        let (c, root, id, owner) = try await fixture(); defer { c.cancelInboxWaits(reason: "done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var worker = Session(projectID: c.state.sessions[0].projectID, title: "Worker", workspace: c.state.sessions[0].workspace)
        worker.parentID = owner; worker.goalID = id; worker.threadID = "w"; c.state.sessions.append(worker)
        let wait = try await startWait(c, owner)
        c.recordCompletion(sessionID: worker.id, turn: ["id": "t", "status": "completed", "items": [["type": "agentMessage", "text": "result"]]])
        let result = await wait.value
        XCTAssertEqual(result["reason"] as? String, "updates")
        XCTAssertEqual((result["messages"] as? [Object])?.count, 1)
        try c.acknowledgeInbox(owner, ids: (result["messages"] as! [Object]).map { $0["id"] as! String })
        let again = await c.waitForInbox(owner, timeout: 0.1)
        XCTAssertEqual(again["reason"] as? String, "timeout")
    }
}
