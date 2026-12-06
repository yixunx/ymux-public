import XCTest
@testable import YmuxCore

/// #412: a Mac asleep on AC power asked its lead about a due check in seven DarkWakes, where the
/// model API couldn't be reached; each ask failed after 17 minutes. Once the Mac fully woke, the
/// backed-off ask waited up to an hour more, and the goal said only that the last turn failed.
final class DarkWakeCheckAskTests: XCTestCase {
    @MainActor private func fixture() async throws -> (c: Coordinator, peer: WebSocketFixture) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-darkwake-ask-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true)
        owner.threadID = "owner-thread"
        var goal = Goal(managerID: owner.id, title: "Backup check")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "external"; goal.background = true
        goal.coordinatorGeneration = 1; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        goal.checks = [GoalCheck(condition: "Backup finished", method: "Read the backup log", nextCheck: Date().addingTimeInterval(-10))]
        c.state.sessions = [owner]; c.state.goals = [goal]
        let peer = try WebSocketFixture(turnOutcomesBeforeAcknowledgement: [])
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        addTeardownBlock { @MainActor in c.client.disconnect(); withExtendedLifetime(peer) {} }
        return (c, peer)
    }
    @MainActor private func goal(_ c: Coordinator) -> Goal { c.state.goals![0] }
    @MainActor private func alerts(_ c: Coordinator) -> Int { (goal(c).ledgerEntries ?? []).filter { $0.kind == BackgroundProblem.entryKind }.count }
    /// Reconciles and delivers as a maintenance tick does; returns the lead's turn if one started.
    @MainActor private func ask(_ c: Coordinator, now: Date = Date()) async throws -> String? {
        try c.reconcileGoals(now: now)
        try await c.deliverGoalReviews()
        return c.state.sessions[0].activeTurn
    }
    @MainActor private func fail(_ c: Coordinator, _ turn: String) {
        c.client.onNotification?("turn/completed", ["threadId": "owner-thread", "turn": ["id": turn, "status": "failed", "error": ["message": "Connection refused"]]])
    }

    // MARK: 1. Not in a maintenance wake

    @MainActor func testNoCheckAskInAMaintenanceWakeAndOneAtTheFullWake() async throws {
        let (c, _) = try await fixture()
        var fullyAwake = false
        c.systemFullyAwake = { fullyAwake }
        for _ in 0..<3 { let turn = try await ask(c); XCTAssertNil(turn) }
        XCTAssertNil(goal(c).checks[0].requestedAt, "the check stays due, not asked")
        XCTAssertEqual(goal(c).reviewState, "none")
        XCTAssertFalse(c.state.receipts.contains { $0.operation == "turn/start" })
        fullyAwake = true
        let turn = try await ask(c)
        XCTAssertNotNil(turn)
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.count, 1)
    }

    @MainActor func testAnAskQueuedBeforeAMaintenanceWakeWaitsForTheFullWake() async throws {
        let (c, _) = try await fixture()
        var fullyAwake = true
        c.systemFullyAwake = { fullyAwake }
        try c.reconcileGoals()
        XCTAssertEqual(goal(c).reviewState, "pending")
        fullyAwake = false
        try await c.deliverGoalReviews()
        XCTAssertNil(c.state.sessions[0].activeTurn); XCTAssertEqual(goal(c).reviewState, "pending")
        fullyAwake = true
        try await c.deliverGoalReviews()
        XCTAssertNotNil(c.state.sessions[0].activeTurn)
    }

    // MARK: 2. At once after a full wake; backoff while awake

    @MainActor func testABackedOffAskGoesOutAtOnceWhenTheMacFullyWakesAndBacksOffAgainIfItFailsAwake() async throws {
        let (c, _) = try await fixture()
        var fullyAwake = true
        c.systemFullyAwake = { fullyAwake }
        c.notePower()
        let asked1 = try await ask(c)
        fail(c, try XCTUnwrap(asked1))
        XCTAssertEqual(goal(c).checks[0].consecutiveAskFailures, 1)
        let failedRetry = try XCTUnwrap(goal(c).checks[0].nextAskAt)
        let asked2 = try await ask(c)
        XCTAssertNil(asked2, "backing off for five minutes")

        // The Mac sleeps; a DarkWake comes after the backoff: nothing goes out.
        fullyAwake = false; c.notePower()
        let asked3 = try await ask(c, now: failedRetry.addingTimeInterval(3600))
        XCTAssertNil(asked3)
        XCTAssertEqual(goal(c).reviewGeneration, 1)
        // The full wake: at once, before the backoff ends.
        fullyAwake = true; c.notePower()
        let asked4 = try await ask(c)
        let retry = try XCTUnwrap(asked4, "asked again at the full wake")
        XCTAssertEqual(goal(c).reviewGeneration, 2)

        // A failure while awake backs off as before (#353).
        fail(c, retry)
        XCTAssertEqual(goal(c).checks[0].consecutiveAskFailures, 2)
        let next = try XCTUnwrap(goal(c).checks[0].nextAskAt)
        let asked5 = try await ask(c)
        XCTAssertNil(asked5)
        c.notePower()
        let asked6 = try await ask(c)
        XCTAssertNil(asked6, "still awake: no new signal")
        let asked7 = try await ask(c, now: next)
        XCTAssertNotNil(asked7)
        XCTAssertEqual(goal(c).reviewGeneration, 3)
    }

    @MainActor func testABackedOffAskGoesOutAtOnceWhenTheNetworkComesBack() async throws {
        let (c, _) = try await fixture()
        c.noteNetwork(online: true)
        c.noteNetwork(online: false)
        let asked8 = try await ask(c)
        fail(c, try XCTUnwrap(asked8))
        let asked9 = try await ask(c)
        XCTAssertNil(asked9)
        c.noteNetwork(online: true)
        let asked10 = try await ask(c)
        XCTAssertNotNil(asked10)
    }

    // MARK: 4. When ymux asks again

    @MainActor func testTheWarningSaysWhenYmuxAsksAgain() async throws {
        let (c, _) = try await fixture()
        let asked11 = try await ask(c)
        fail(c, try XCTUnwrap(asked11))
        let next = try XCTUnwrap(goal(c).checks[0].nextAskAt)
        let at = GoalRepeat.format(next, "HH:mm")
        XCTAssertEqual(c.leadTurnFailure(goal(c)), "The lead agent's last turn failed: Connection refused. ymux asks again at \(at), or when the Mac fully wakes.")
        c.reconcileBackgroundGoals()
        XCTAssertEqual(goal(c).backgroundProblems?.first?.reason, c.leadTurnFailure(goal(c)))
        XCTAssertEqual(c.view.visibleCheckRetryFailure(goal(c), now: next.addingTimeInterval(1)),
                       "The lead agent's last turn failed: Connection refused. ymux asks again once the Mac is fully awake.")
        // While the goal is the lead's own to work on, ymux doesn't ask; nor does the warning say it will.
        c.state.goals?[0].workState = "agent"
        XCTAssertEqual(c.leadTurnFailure(goal(c)), "The lead agent's last turn failed: Connection refused.")
    }

    // MARK: 5. A new turn clears the warning

    @MainActor func testANewLeadTurnClearsTheWarningAndAFailedRetryShowsItAgain() async throws {
        let (c, _) = try await fixture()
        let lead = c.state.sessions[0].id
        let asked12 = try await ask(c)
        fail(c, try XCTUnwrap(asked12))
        c.reconcileBackgroundGoals()
        let first = try XCTUnwrap(goal(c).checkRetryFailureKey)
        XCTAssertEqual(goal(c).backgroundProblems?.map(\.key), [first]); XCTAssertEqual(alerts(c), 1)

        // An unrelated turn (the user's message), and Claude Code about to start one.
        c.observe("turn/started", ["threadId": "owner-thread", "turn": ["id": "reply"]])
        XCTAssertNil(c.leadTurnFailure(goal(c)))
        c.observe("turn/completed", ["threadId": "owner-thread", "turn": ["id": "reply", "status": "interrupted"]])
        XCTAssertNotNil(c.leadTurnFailure(goal(c)))
        c.noteClaudeTurnStarting(lead)
        XCTAssertNil(c.leadTurnFailure(goal(c)))
        c.clearClaudeTurnStarting(lead)

        // The check's own retry: from the moment it's sent.
        let retryAt = try XCTUnwrap(goal(c).checks[0].nextAskAt)
        try c.reconcileGoals(now: retryAt)
        c.state.goals?[0].reviewState = "sending"
        XCTAssertNil(c.leadTurnFailure(goal(c)), "being sent")
        c.state.goals?[0].reviewState = "pending"
        try await c.deliverGoalReviews()
        let retry = try XCTUnwrap(c.state.sessions[0].activeTurn)
        XCTAssertNil(c.leadTurnFailure(goal(c)), "running")
        XCTAssertNil(c.attentionNote(goal(c)))
        c.reconcileBackgroundGoals()
        XCTAssertNil(goal(c).backgroundProblems)

        // It fails again: the new failure shows, and the user isn't told a second time.
        fail(c, retry)
        c.reconcileBackgroundGoals()
        let second = try XCTUnwrap(goal(c).checkRetryFailureKey)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(goal(c).backgroundProblems?.map(\.key), [second])
        XCTAssertTrue(c.leadTurnFailure(goal(c))?.hasPrefix("The lead agent's last turn failed: Connection refused. ymux asks again at") == true)
        XCTAssertEqual(alerts(c), 1)

        // Then it succeeds.
        let next = try XCTUnwrap(goal(c).checks[0].nextAskAt)
        try c.reconcileGoals(now: next)
        try await c.deliverGoalReviews()
        c.client.onNotification?("turn/completed", ["threadId": "owner-thread", "turn": ["id": try XCTUnwrap(c.state.sessions[0].activeTurn), "status": "completed"]])
        XCTAssertNil(goal(c).checkRetryFailure); XCTAssertNil(c.leadTurnFailure(goal(c)))
    }
}
