import XCTest
@testable import YmuxCore

/// #406: a send whose outcome ymux can't tell counts as not delivered, and nothing waits for proof.
/// One watchdog restarts an agent with work waiting that isn't connected, every three minutes of
/// awake time, until it connects.
@MainActor final class UncertainDeliveryTests: XCTestCase {
    private func fixture() async throws -> HibernationFixture {
        let f = try HibernationFixture(hibernates: false); addTeardownBlock { @MainActor in f.tearDown() }
        try await f.settle()
        f.c.terminalPromptAckTimeout = 0.3
        return f
    }
    private func goal(_ f: HibernationFixture) -> Goal { f.c.state.goals![0] }
    /// The lead's sends have settled one way or the other.
    private func settled(_ f: HibernationFixture) -> Bool {
        !f.c.inFlight.contains(f.lead) && goal(f).reviewState != "sending" && f.session(f.lead).activity == "Idle"
    }

    // MARK: 1. Not knowing holds nothing up

    func testAnUnknownOutcomeHoldsNothingAndWhatItCarriedGoesAgain() async throws {
        let f = try await fixture(), c = f.c
        f.dropsPrompts = 1
        try c.postGoalLedgerReply(f.goal, text: "Push it")
        await f.ticking("dropped") { f.dropped.count == 1 && self.settled(f) }
        XCTAssertEqual(c.state.receipts.last { $0.sessionID == f.lead }?.state, "Outcome unknown")
        // Taken as not delivered: nothing is unknown, nothing asks the user, the reply is still unread.
        XCTAssertEqual(goal(f).reviewState, "pending")
        XCTAssertFalse((goal(f).reviewEvents ?? []).contains { $0.delivery != "pending" && $0.delivery != "consumed" })
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        XCTAssertEqual(c.view.backgroundProblems(goal(f)).map(\.kind), [])
        XCTAssertFalse(c.attentionNote(goal(f))?.contains("confirm") == true)
        c.updateRetry = [:]
        await f.ticking("sent again") { f.texts(f.lead).count == 1 && self.settled(f) && self.goal(f).reviewState == "none" }
        let again = f.texts(f.lead)[0]
        XCTAssertTrue(again.hasPrefix(Coordinator.resendNote), again); XCTAssertTrue(again.contains("Push it"), again)
        // The next one goes as usual: no note, and only what's new.
        try c.postGoalLedgerReply(f.goal, text: "Then tag it")
        await f.ticking("next") { f.texts(f.lead).count == 2 && self.settled(f) }
        XCTAssertFalse(f.texts(f.lead)[1].contains(Coordinator.resendNote)); XCTAssertTrue(f.texts(f.lead)[1].contains("Then tag it"))
        XCTAssertFalse(f.texts(f.lead)[1].contains("Push it"), "seen once it arrived")
        XCTAssertEqual(f.mostAtOnce, 1)
    }

    func testTheSameContentGoesOutAtMostThreeTimesThenWaitsForSomethingNew() async throws {
        let f = try await fixture(), c = f.c
        f.dropsPrompts = 10
        try c.postGoalLedgerReply(f.goal, text: "Push it")
        for attempt in 1...3 {
            await f.ticking("attempt \(attempt)") { f.dropped.count == attempt && self.settled(f) }
            // Not a refusal: the goal doesn't say it can't send.
            XCTAssertNil(c.updateNotSentNote(goal(f))); XCTAssertEqual(c.updateRetry[f.lead]?.attempts, 0)
            c.updateRetry = [:]
        }
        for _ in 0..<15 { await f.tick(); c.updateRetry = [:]; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(f.dropped.count, 3, "not over and over")
        XCTAssertTrue(f.dropped.allSatisfy { $0.text.contains("Push it") })
        XCTAssertFalse(f.dropped[0].text.contains(Coordinator.resendNote)); XCTAssertTrue(f.dropped[1].text.hasPrefix(Coordinator.resendNote))
        XCTAssertTrue(c.updateIsSpent(goal(f))); XCTAssertEqual(goal(f).reviewState, "pending")
        XCTAssertEqual(c.view.backgroundProblems(goal(f)).map(\.kind), [])
        // Something new goes out, and takes what's still unread along.
        f.dropsPrompts = 0
        try c.postGoalLedgerReply(f.goal, text: "Any news?")
        await f.ticking("delivered") { f.texts(f.lead).count == 1 && self.settled(f) }
        let text = f.texts(f.lead)[0]
        XCTAssertTrue(text.contains("Push it") && text.contains("Any news?"), text)
    }

    func testMailWhoseDeliveryIsUnknownGoesAgainAtMostThreeTimes() async throws {
        let f = try await fixture(), c = f.c
        f.dropsPrompts = 10
        _ = try c.sendMessage(from: f.lead, to: f.worker, text: "Rebase on main")
        func idle() -> Bool { !c.inFlight.contains(f.worker) && f.session(f.worker).activity == "Idle" }
        for attempt in 1...3 {
            await f.ticking("attempt \(attempt)") { f.dropped.count == attempt && idle() }
            c.idleMailRetry = [:]
        }
        for _ in 0..<15 { await f.tick(); c.idleMailRetry = [:]; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(f.dropped.count, 3)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"], "still unread")
        XCTAssertTrue(f.dropped[2].text.hasPrefix(Coordinator.resendNote))
        f.dropsPrompts = 0
        _ = try c.sendMessage(from: f.lead, to: f.worker, text: "And run the tests")
        await f.ticking("delivered") { f.texts(f.worker).count == 1 && idle() }
        XCTAssertTrue(f.texts(f.worker)[0].contains("Rebase on main") && f.texts(f.worker)[0].contains("And run the tests"))
    }

    func testWhatWasInDoubtWhenYmuxStoppedGoesAgainWithTheNote() async throws {
        let f = try await fixture()
        let revision = goal(f).revision
        f.c.state.goals![0].reviewState = "unknown"
        f.c.state.goals![0].reviewEvents = [GoalReviewEvent(reason: "A watched PR changed", generation: 1, observedRevision: revision, delivery: "unknown")]
        var mail = SupervisorUpdate(sourceID: f.worker, managerID: f.lead, kind: "Message", detail: "Done", goalID: f.goal); mail.delivery = "sending"
        f.c.state.supervisorUpdates = [mail]
        try f.c.persist()
        try await f.restart()
        let c = f.c
        XCTAssertEqual(goal(f).reviewState, "pending")
        XCTAssertEqual(goal(f).reviewEvents?.map(\.delivery), ["pending"]); XCTAssertEqual(goal(f).reviewEvents?.first?.uncertainSends, 1)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"]); XCTAssertEqual(c.state.supervisorUpdates?.first?.uncertainSends, 1)
        XCTAssertTrue(c.withResendNote(f.lead, "x").hasPrefix(Coordinator.resendNote))
        XCTAssertFalse(c.withResendNote(f.worker, "x").hasPrefix(Coordinator.resendNote))
    }

    // MARK: 2. The watchdog

    /// The lead's process ended and nothing started it again; the user replied.
    private func unreachable(_ f: HibernationFixture) throws -> () -> Void {
        var awake: TimeInterval = 1000
        f.c.hibernation.clocks = { (Date(), awake) }
        f.c.terminalConnectTimeout = 0.2
        f.crash(f.lead)
        try f.c.postGoalLedgerReply(f.goal, text: "Anything new?")
        f.c.watchdogTick()
        f.launches = []
        // Ten seconds of awake time, as maintenance ticks.
        return { awake += 10; f.c.watchdogTick() }
    }
    private func minutes(_ n: Double, _ advance: () -> Void) { for _ in 0..<Int(n * 6) { advance() } }

    func testAnAgentThatIsntConnectedIsRestartedEveryThreeMinutesUntilItConnects() async throws {
        let f = try await fixture(), c = f.c
        f.neverConnects = true
        let advance = try unreachable(f)
        minutes(2.9, advance)
        XCTAssertEqual(f.launches, [], "not before three minutes"); XCTAssertNil(c.view.reconnectNote(f.session(f.lead)))
        for attempt in 1...4 {
            minutes(3, advance)
            await f.until("attempt \(attempt)") { f.launches.count == attempt && !c.restartingAgents.contains(f.lead) }
            XCTAssertEqual(c.view.reconnectNote(f.session(f.lead)), "Reconnecting (attempt \(attempt))")
        }
        // Nothing for the user to do: no note, no problem, no alert.
        XCTAssertNil(c.attentionNote(goal(f)))
        XCTAssertEqual(c.view.backgroundProblems(goal(f)).map(\.kind), [])
        XCTAssertNil(c.claudeStartProblems[f.lead])
        XCTAssertTrue(c.goalMessageWait(goal(f))?.contains("nobody needs to do anything") == true)
        XCTAssertEqual(f.mostAtOnce, 1); XCTAssertEqual(f.stops.filter { $0 == f.lead }.count, 4, "each restart ends the last one first")
        // It connects at the next one, gets the reply once, and the note goes.
        f.neverConnects = false
        minutes(3, advance)
        await f.ticking("delivered") { f.texts(f.lead).count == 1 && f.session(f.lead).activeTurn == nil }
        await f.until("its status is ordinary again") { advance(); return c.view.reconnectNote(f.session(f.lead)) == nil }
        XCTAssertEqual(f.texts(f.lead).count, 1)
        XCTAssertTrue(f.texts(f.lead)[0].contains("Anything new?"))
        XCTAssertTrue(f.log.contains("watchdog: not connected for 180 s with work waiting; restarting it (attempt 5)"), f.log)
    }

    /// Killed mid-turn after the reply reached it: nothing is pending, but its turn never ended. The
    /// restart records the turn as interrupted, so the lead isn't left as it was.
    func testAnAgentKilledMidTurnIsRestarted() async throws {
        let f = try await fixture(), c = f.c
        var awake: TimeInterval = 1000
        c.hibernation.clocks = { (Date(), awake) }
        f.turnTime = 5_000_000_000
        try c.postGoalLedgerReply(f.goal, text: "Push it")
        await f.ticking("in its turn, acknowledged") { f.texts(f.lead).count == 1 && f.session(f.lead).activeTurn != nil && self.goal(f).reviewState == "none" && !c.inFlight.contains(f.lead) }
        f.crash(f.lead)
        // The reply goes again as soon as it restarts: that turn ends at once, or it would look unsettled.
        f.turnTime = 0
        c.watchdogTick(); f.launches = []
        XCTAssertEqual(goal(f).reviewState, "none", "nothing pending: it had the reply")
        minutes(3) { awake += 10; c.watchdogTick() }
        await f.until("restarted") { f.launches == [f.lead] && !c.restartingAgents.contains(f.lead) }
        await f.until("its turn settled") { f.session(f.lead).activeTurn == nil && f.connected.contains(f.lead) }
        XCTAssertEqual(f.mostAtOnce, 1)
        // Whether it handled the reply is unknown: it goes again, saying so.
        await f.ticking("sent again") { f.texts(f.lead).count == 2 && f.session(f.lead).activeTurn == nil && self.goal(f).reviewState == "none" }
        XCTAssertTrue(f.texts(f.lead)[1].hasPrefix(Coordinator.resendNote), f.texts(f.lead)[1])
    }

    /// Stopped in its turn (alive, its heartbeat gone): restarted too, the old process ended first.
    func testAnAgentStuckInATurnIsRestarted() async throws {
        let f = try await fixture(), c = f.c
        var awake: TimeInterval = 1000
        c.hibernation.clocks = { (Date(), awake) }
        f.turnTime = 30_000_000_000
        try c.postGoalLedgerReply(f.goal, text: "Push it")
        await f.ticking("in its turn, acknowledged") { f.texts(f.lead).count == 1 && f.session(f.lead).activeTurn != nil && self.goal(f).reviewState == "none" && !c.inFlight.contains(f.lead) }
        // Its process stops answering: the heartbeat goes stale while ymux still has it connected.
        c.claudeHeartbeats[f.lead] = Date().addingTimeInterval(-60)
        f.c.fakeTerminals.running = { _ in true }
        c.watchdogTick(); f.launches = []; f.stops = []
        minutes(3) { awake += 10; c.claudeHeartbeats[f.lead] = Date().addingTimeInterval(-60); c.watchdogTick() }
        await f.until("restarted") { f.stops == [f.lead] && f.launches == [f.lead] && !c.restartingAgents.contains(f.lead) }
        XCTAssertEqual(f.mostAtOnce, 1)
    }

    func testSleepAndMaintenanceWakesDontCount() async throws {
        let f = try await fixture(), c = f.c
        f.neverConnects = true
        let advance = try unreachable(f)
        var fullyAwake = false
        c.systemFullyAwake = { fullyAwake }
        minutes(30, advance)
        XCTAssertEqual(f.launches, [], "a DarkWake doesn't count")
        fullyAwake = true
        // Asleep in between: the awake clock doesn't move then. A tick that comes late counts as one.
        let base = try XCTUnwrap(c.watchdogClock)
        c.hibernation.clocks = { (Date().addingTimeInterval(3600), base + 3000) }
        c.watchdogTick()
        XCTAssertEqual(c.watchdog[f.lead], 30); XCTAssertEqual(f.launches, [])
    }

    func testWhatOnlyTheUserCanDoIsLeftToThem() async throws {
        let f = try await fixture(), c = f.c
        f.neverConnects = true
        let advance = try unreachable(f)
        // Claude Code asks whether to trust the folder.
        c.fakeTerminals.screens[f.lead] = "Quicksafetycheck:Isthisaprojectyoucreatedoroneyoutrust?\n❯No,exit\nYes,Itrustthisfolder"
        minutes(10, advance)
        XCTAssertEqual(f.launches, [], "a restart would only ask again")
        try? await c.ensureTerminalCLI(f.lead, timeout: 0.1)
        XCTAssertTrue(c.attentionNote(goal(f))?.contains("trust this folder") == true)
        XCTAssertTrue(c.view.leadNeedsTerminal(goal(f)), "the goal page offers its terminal")
        // Claude Code isn't installed.
        c.fakeTerminals.screens[f.lead] = nil; f.launches = []
        c.state.settings.claudeExecutable = "/nonexistent/claude"
        minutes(10, advance)
        XCTAssertEqual(f.launches, [])
    }

    func testARestartNeverStartsASecondProcess() async throws {
        let f = try await fixture(), c = f.c
        c.agentExitWait = 0.2
        let advance = try unreachable(f)
        // The lead's earlier process hasn't exited.
        let stubborn = Process(); stubborn.executableURL = URL(fileURLWithPath: "/bin/sleep"); stubborn.arguments = ["60"]; try stubborn.run()
        defer { if stubborn.isRunning { stubborn.terminate() } }
        AgentProcess.record(stubborn.processIdentifier, prefix: c.agentProcessFolder(f.session(f.lead)).appendingPathComponent(UUID().uuidString + ".").path)
        for attempt in 1...2 {
            minutes(3, advance)
            await f.until("attempt \(attempt)") { c.view.reconnectAttempts[f.lead] == attempt && !c.restartingAgents.contains(f.lead) }
            await f.until("refused") { f.log.components(separatedBy: "watchdog: restart failed").count == attempt + 1 }
        }
        XCTAssertEqual(f.launches, [], "not over a process that's still there"); XCTAssertTrue(stubborn.isRunning, "and it isn't killed")
        stubborn.terminate(); stubborn.waitUntilExit()
        minutes(3, advance)
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertEqual(f.mostAtOnce, 1)
    }
}
