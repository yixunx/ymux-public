import XCTest
@testable import YmuxCore
#if os(macOS)
@testable import YmuxMac
#endif

/// #405: a hibernated lead resumed in a maintenance wake never connected, ymux logged it connected
/// anyway, and the goal page offered fixes that couldn't reach it.
@MainActor final class DarkWakeTests: XCTestCase {
    private func down() async throws -> HibernationFixture {
        let f = try HibernationFixture(); addTeardownBlock { @MainActor in f.tearDown() }
        try await f.settle(); await f.hibernate(f.lead); await f.hibernate(f.worker); f.launches = []; f.delivered = []
        f.c.hibernation.fullWakePoll = 0.02
        return f
    }
    private func goal(_ f: HibernationFixture) -> Goal { f.c.state.goals![0] }
    private func alerts(_ f: HibernationFixture) -> [String] { (goal(f).ledgerEntries ?? []).filter { $0.kind == BackgroundProblem.entryKind }.map(\.body) }

    // MARK: 1. Not in a maintenance wake

    func testNothingIsResumedInAMaintenanceWakeAndEverythingOnceAfterIt() async throws {
        let f = try await down(), c = f.c
        var fullyAwake: Bool? = false
        c.systemFullyAwake = { fullyAwake }
        try c.postGoalLedgerReply(f.goal, text: "Anything new?")
        for _ in 0..<20 { await f.tick(); try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(f.launches, [], "no process in a DarkWake")
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertEqual(goal(f).reviewState, "pending")
        XCTAssertFalse(c.state.receipts.contains { $0.sessionID == f.lead && ["Requested", "Outcome unknown"].contains($0.state) })
        XCTAssertEqual(c.view.backgroundProblems(goal(f)).map(\.kind), [], "waiting for a full wake isn't a problem")
        // Nothing is delivered in a DarkWake (#412), so no wake is even started for it.
        XCTAssertTrue(c.hibernation.wakes.isEmpty)
        fullyAwake = true
        await f.ticking("delivered") { f.texts(f.lead).count == 1 && f.session(f.lead).activeTurn == nil }
        for _ in 0..<5 { await f.tick() }
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertEqual(f.texts(f.lead).count, 1)
    }

    func testAWakeStartedInAMaintenanceWakeWaitsForTheFullWake() async throws {
        let f = try await down(), c = f.c
        var fullyAwake = false
        c.systemFullyAwake = { fullyAwake }
        let waking = Task { try await c.wake(f.lead, for: .work) }
        await f.until("deferred") { f.log.contains("resume deferred: dark wake (no graphics)") }
        XCTAssertEqual(f.launches, [])
        fullyAwake = true
        try await waking.value
        XCTAssertEqual(f.launches, [f.lead])
        XCTAssertTrue(f.log.contains("resumed after dark wake: the Mac is fully awake"))
    }

    /// #412: on AC power a DarkWake lasted up to 2 hours, and every deferred resume ended through
    /// the old "3 min without graphics" fallback, inside the DarkWake.
    func testALongMaintenanceWakeIsntTakenAsAwake() async throws {
        let f = try await down(), c = f.c
        var fullyAwake = false
        c.systemFullyAwake = { fullyAwake }
        // Each step is ten minutes later, awake and without sleep: three hours in all.
        var awake: TimeInterval = 0, wall = Date()
        c.hibernation.clocks = { (wall, awake) }
        let waking = Task { try await c.wake(f.lead, for: .work) }
        for _ in 0..<18 {
            awake += 600; wall = wall.addingTimeInterval(600)
            c.notePower(); try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(f.launches, [], "still a DarkWake")
        XCTAssertNil(c.hibernation.lastWakeOrReconnect, "not a full wake either")
        XCTAssertFalse(f.log.contains("without graphics,"))
        fullyAwake = true
        try await waking.value
        XCTAssertEqual(f.launches, [f.lead])
        XCTAssertTrue(f.log.contains("resumed after dark wake: the Mac is fully awake"))
    }

    func testAFullWakeIsNotedAfterSleepOrAMaintenanceWakeOrWhenTheNetworkReturns() async throws {
        let f = try await down(), c = f.c
        var fullyAwake: Bool? = true
        c.systemFullyAwake = { fullyAwake }
        var awake: TimeInterval = 100, wall = Date(timeIntervalSince1970: 1_000_000)
        c.hibernation.clocks = { (wall, awake) }
        func tick(_ seconds: TimeInterval, slept: TimeInterval = 0) { awake += seconds; wall = wall.addingTimeInterval(seconds + slept); c.notePower() }
        c.notePower(); tick(2); tick(2)
        XCTAssertNil(c.hibernation.lastWakeOrReconnect, "awake all along")
        tick(2, slept: 3600)
        XCTAssertEqual(c.hibernation.lastWakeOrReconnect, wall, "slept, then woke fully")
        let slept = wall
        fullyAwake = false; tick(2, slept: 3600); tick(2)
        XCTAssertEqual(c.hibernation.lastWakeOrReconnect, slept, "a DarkWake isn't a full wake")
        fullyAwake = true; tick(2)
        XCTAssertEqual(c.hibernation.lastWakeOrReconnect, wall, "fully awake after a DarkWake")
        let woke = wall
        fullyAwake = nil; tick(2); tick(2)
        XCTAssertEqual(c.hibernation.lastWakeOrReconnect, woke, "unknown is taken as awake, as before")
        c.noteNetwork(online: true); tick(2)
        XCTAssertEqual(c.hibernation.lastWakeOrReconnect, woke)
        c.noteNetwork(online: false); tick(2); c.noteNetwork(online: true)
        XCTAssertEqual(c.hibernation.lastWakeOrReconnect, wall, "the network came back")
    }

    func testWhenItCantBeToldItResumesAsBefore() async throws {
        let f = try await down(), c = f.c
        c.systemFullyAwake = { nil }
        try c.postGoalLedgerReply(f.goal, text: "Anything new?")
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        XCTAssertFalse(f.log.contains("deferred"))
    }

    #if os(macOS)
    func testAWakeWithoutVideoIsAMaintenanceWake() {
        // pmset's [CDNVA] fully awake, [CDN] a DarkWake, nothing while going to sleep.
        XCTAssertTrue(SystemPower.fullyAwake(capabilities: 0x1f))
        XCTAssertFalse(SystemPower.fullyAwake(capabilities: 0x19))
        XCTAssertFalse(SystemPower.fullyAwake(capabilities: 0))
        // This Mac is awake while the tests run; nil only without IOKit's function.
        XCTAssertNotEqual(SystemPower.fullyAwake(), false)
    }
    #endif

    // MARK: 5. Connected only once the plugin has ymux's answer

    func testAReadyWhoseAnswerNeverReachedThePluginIsntConnected() async throws {
        let f = try await down(), c = f.c
        f.losesReadyAnswer = true; c.hibernation.heartbeatWait = 0.3
        try c.postGoalLedgerReply(f.goal, text: "Anything new?")
        await f.until("given up", 5) { c.hibernation.failures[f.lead] != nil && c.hibernation.wakes.isEmpty }
        XCTAssertTrue(c.claudeReady.contains(f.lead), "ymux did answer its ready")
        XCTAssertTrue(f.session(f.lead).isHibernated, "not connected, so still hibernated")
        XCTAssertFalse(f.log.contains("\(f.lead.prefix(8)) connected"), f.log)
        XCTAssertTrue(f.log.contains("its plugin said it's ready; waiting for its first heartbeat"))
        XCTAssertTrue(c.claudeNotConnected.contains(f.lead))
        // Nothing was offered to it, so nothing is in doubt: the reply waits.
        for _ in 0..<10 { await f.tick() }
        XCTAssertEqual(goal(f).reviewState, "pending"); XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        XCTAssertFalse(c.state.receipts.contains { $0.sessionID == f.lead && ["Requested", "Outcome unknown"].contains($0.state) })
        XCTAssertEqual(f.launches, [f.lead], "not started over its running process")
        XCTAssertEqual(f.texts(f.lead), [])
    }

    func testAWokenAgentThatPollsIsConnectedAtItsFirstHeartbeat() async throws {
        let f = try await down(), c = f.c
        try await c.wake(f.lead)
        XCTAssertNil(f.session(f.lead).hibernatedAt); XCTAssertFalse(c.claudeAwaitingHeartbeat.contains(f.lead))
        let log = f.log
        let ready = try XCTUnwrap(log.range(of: "\(f.lead.prefix(8)) its plugin said it's ready")), connected = try XCTUnwrap(log.range(of: "\(f.lead.prefix(8)) connected, hibernated for"))
        XCTAssertLessThan(ready.lowerBound, connected.lowerBound)
    }

    // MARK: 4. What the goal page offers

    /// Since #406 the watchdog restarts it by itself, so the goal asks nothing of the user: no note,
    /// no problem, no alert. Restart lead is still there for whoever wants it now.
    func testALeadThatDidntConnectAsksNothingOfTheUser() async throws {
        let f = try await down(), c = f.c
        f.losesReadyAnswer = true; c.hibernation.heartbeatWait = 0.3
        try c.postGoalLedgerReply(f.goal, text: "Anything new?")
        await f.until("given up", 5) { c.hibernation.failures[f.lead] != nil && c.hibernation.wakes.isEmpty }
        for _ in 0..<5 { await f.tick(); c.reconcileBackgroundGoals() }
        XCTAssertTrue(c.view.leadNotConnected(goal(f))); XCTAssertTrue(c.view.leadNeedsTerminal(goal(f)))
        XCTAssertNil(c.attentionNote(goal(f))); XCTAssertNil(c.claudeStartProblems[f.lead])
        XCTAssertEqual(c.view.backgroundProblems(goal(f)).map(\.kind), [])
        XCTAssertEqual(alerts(f).count, 0)
        XCTAssertTrue(c.goalMessageWait(goal(f))?.contains("nobody needs to do anything") == true)
    }

    func testRestartLeadEndsTheProcessThatDidntConnectAndDeliversOnce() async throws {
        let f = try await down(), c = f.c
        f.losesReadyAnswer = true; c.hibernation.heartbeatWait = 0.3
        try c.postGoalLedgerReply(f.goal, text: "Anything new?")
        await f.until("given up", 5) { c.hibernation.failures[f.lead] != nil && c.hibernation.wakes.isEmpty }
        f.losesReadyAnswer = false
        try await c.restartGoalLead(f.goal)
        XCTAssertEqual(f.stops, [f.lead], "the process that didn't connect is ended"); XCTAssertEqual(f.launches, [f.lead, f.lead])
        XCTAssertEqual(f.connected, [f.lead], "one process")
        await f.ticking("delivered") { f.texts(f.lead).count == 1 && f.session(f.lead).activeTurn == nil && self.goal(f).reviewState == "none" }
        for _ in 0..<5 { await f.tick() }
        XCTAssertEqual(f.texts(f.lead).count, 1); XCTAssertTrue(f.texts(f.lead)[0].contains("Anything new?"))
        XCTAssertNil(f.session(f.lead).hibernatedAt); XCTAssertFalse(c.view.leadNotConnected(goal(f)))
        XCTAssertNil(c.claudeStartProblems[f.lead]); XCTAssertEqual(c.view.backgroundProblems(goal(f)).map(\.kind), [])
        XCTAssertTrue(f.log.contains("\(f.lead.prefix(8)) connected, hibernated for"))
    }

    func testSomeoneWaitingForTheWakeThatRestartLeadEndsGetsTheNextOne() async throws {
        let f = try await down(), c = f.c
        f.losesReadyAnswer = true; c.hibernation.heartbeatWait = 30
        let waiting = Task { try await c.wake(f.lead, for: .work) }
        await f.until("ready answered") { c.claudeAwaitingHeartbeat.contains(f.lead) }
        f.losesReadyAnswer = false
        try await c.restartGoalLead(f.goal)
        try await waiting.value
        XCTAssertFalse(f.session(f.lead).isHibernated); XCTAssertEqual(f.launches, [f.lead, f.lead]); XCTAssertEqual(f.connected, [f.lead])
    }

    func testLoginOrTrustIsNamedOnlyWhenItsTerminalShowsThatDialog() async throws {
        let f = try await down(), c = f.c
        f.neverConnects = true
        do { try await c.ensureTerminalCLI(f.lead, timeout: 0.2); XCTFail("connected") } catch {
            for word in ["login", "log in", "trust"] { XCTAssertFalse(error.localizedDescription.localizedCaseInsensitiveContains(word), error.localizedDescription) }
        }
        c.fakeTerminals.screens[f.lead] = "Accessingworkspace:\n/private/tmp/proj\nQuicksafetycheck:Isthisaprojectyoucreatedoroneyoutrust?\n❯No,exit\nYes,Itrustthisfolder\nEntertoconfirm·Esctocancel"
        c.claudeNotConnected.remove(f.lead)
        do { try await c.ensureTerminalCLI(f.lead, timeout: 0.2); XCTFail("connected") } catch {
            XCTAssertTrue(error.localizedDescription.contains("whether to trust this folder"), error.localizedDescription)
        }
        XCTAssertFalse(c.claudeNotConnected.contains(f.lead), "a dialog the user can answer isn't a stuck process")
        XCTAssertEqual(ClaudeStartDialog.seen(on: "Select login method:\n 1. Claude account"), .login)
        XCTAssertNil(ClaudeStartDialog.seen(on: "Please run /login · API Error: 401"), "an old error in the conversation isn't a dialog")
    }
}
