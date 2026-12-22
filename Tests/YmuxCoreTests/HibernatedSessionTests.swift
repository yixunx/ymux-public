import XCTest
import CSQLite
import YmuxProtocol
@testable import YmuxCore

/// #390: ending an idle agent's process, keeping it ended, and starting it again for work.
@MainActor final class HibernatedSessionTests: XCTestCase {
    private func fixture(hibernates: Bool = true) throws -> HibernationFixture {
        let f = try HibernationFixture(hibernates: hibernates)
        addTeardownBlock { @MainActor in f.tearDown() }
        return f
    }
    private func kinds(_ f: HibernationFixture, _ id: String, manual: Bool = false) -> [HibernationBlocker.Kind] { f.c.hibernationBlockers(id, manual: manual).map(\.kind) }
    private func sql(_ f: HibernationFixture, _ text: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(f.c.directory.appendingPathComponent("ymux.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, text, nil, nil, nil), SQLITE_OK); sqlite3_close(db)
    }

    // MARK: Conditions, as the coordinator sees them

    func testEachPartOfItsStateIsLookedAt() async throws { try await eachPartOfItsStateIsLookedAt(waitsForUser: false) }
    /// Phase (a): a goal waiting for the user, with an open action and no check. Every other condition holds as before.
    func testEachPartOfItsStateIsLookedAtWhileItsGoalWaitsForTheUser() async throws { try await eachPartOfItsStateIsLookedAt(waitsForUser: true) }
    private func eachPartOfItsStateIsLookedAt(waitsForUser: Bool) async throws {
        let f = try HibernationFixture(waitsForUser: waitsForUser); addTeardownBlock { @MainActor in f.tearDown() }
        let c = f.c
        try await f.settle()
        XCTAssertEqual(kinds(f, f.lead), []); XCTAssertEqual(kinds(f, f.worker), [])
        XCTAssertEqual(kinds(f, f.manager).first, .role)
        let goal = { (change: (inout Goal) -> Void) in change(&c.state.goals![0]) }
        func check(_ name: String, _ id: String?, _ kind: HibernationBlocker.Kind, _ change: () -> Void, undo: () -> Void, line: UInt = #line) {
            change(); XCTAssertTrue(kinds(f, id ?? f.lead).contains(kind), "\(name): \(kinds(f, id ?? f.lead))", line: line)
            undo(); XCTAssertEqual(kinds(f, id ?? f.lead), [], "after " + name, line: line)
        }
        func session(_ name: String, _ kind: HibernationBlocker.Kind, of id: String? = nil, _ change: (inout Session) -> Void, line: UInt = #line) {
            let before = f.session(id ?? f.lead)
            check(name, id, kind, { change(&c.state.sessions[f.index(id ?? f.lead)]) }, undo: { c.state.sessions[f.index(id ?? f.lead)] = before }, line: line)
        }
        func inGoal(_ name: String, _ kind: HibernationBlocker.Kind, of id: String? = nil, _ change: (inout Goal) -> Void, line: UInt = #line) {
            let before = c.state.goals![0]
            check(name, id, kind, { goal(change) }, undo: { c.state.goals![0] = before }, line: line)
        }
        check("setting", nil, .turnedOff, { c.state.settings.hibernateIdleAgents = false }, undo: { c.state.settings.hibernateIdleAgents = nil })
        check("host", nil, .otherHost, { c.hibernatesOnThisHost = false }, undo: { c.hibernatesOnThisHost = true })
        session("provider", .notClaude) { $0.modelChoice = ModelChoice(provider: .codex, model: "m", effort: "") }
        session("archived", .notLive) { $0.archived = true }
        session("no conversation", .notLive) { $0.threadID = "" }
        session("side chat", .role, of: f.worker) { $0.standalone = true; $0.sideChatGoalID = f.goal }
        session("quick chat", .role, of: f.worker) { $0.standalone = true; $0.quickChat = true }
        session("subordinate manager", .role, of: f.worker) { $0.manager = true }
        session("no goal", .role, of: f.worker) { $0.goalID = nil }
        session("an earlier lead", .role) { $0.coordinatorGeneration = 0 }
        session("turn", .notIdle) { $0.activeTurn = "t"; $0.activity = "Running" }
        session("unknown", .notIdle) { $0.activity = "Unknown" }
        session("interrupted", .turnNotCompleted) { $0.reportedTurnStatus = "interrupted" }
        session("never had a turn", .noTurnYet) { $0.reportedTurnID = nil }
        session("a mode ymux doesn't know", .modeUnknown) { $0.claudePermissionMode?.mode = "superUser" }
        session("external terminal", .externalTerminal) { $0.terminalPID = 4242 }
        inGoal("done", .goal) { $0.status = "done" }
        inGoal("work for an agent, in the foreground", .notWaiting, of: f.worker) { $0.workState = "agent"; $0.background = nil }
        // Waiting for the user is in scope (phase a); an agent of the goal asking in its terminal isn't.
        for (name, change) in [("waits for the user", { (g: inout Goal) in g.workState = "human"; g.humanActions = ["Decide"] }), ("an action, in the foreground", { (g: inout Goal) in g.humanActions = ["Decide"]; g.background = nil })] {
            let before = c.state.goals![0]; goal(change); XCTAssertEqual(kinds(f, f.lead), [], name); XCTAssertEqual(kinds(f, f.worker), [], name); c.state.goals![0] = before
        }
        check("its worker asks something", nil, .waitsForUser, { c.attention.append(Attention(id: "w", wireID: "w", method: "claude/requestApproval", params: [:], sessionID: f.worker, generation: 0)) }, undo: { c.attention.removeAll() })
        if waitsForUser {
            // Nothing to wake it but the user and the 14-day keep-alive; a check still counts when it has one.
            let open = c.state.goals![0]
            goal { $0.checks = [GoalCheck(condition: "CI", method: "gh", nextCheck: Date().addingTimeInterval(20 * 86400))] }; XCTAssertEqual(kinds(f, f.lead), [], "check far")
            inGoal("check due", .checkSoon) { $0.checks[0].nextCheck = Date() }
            c.state.goals![0] = open
            inGoal("its last action done, so its lead has work", .notWaiting, of: f.worker) { $0.humanActions = []; $0.workState = "agent" }
        } else {
            inGoal("no check", .noNextCheck) { $0.checks = [] }
            inGoal("check due", .checkSoon) { $0.checks[0].nextCheck = Date() }
            inGoal("check far", .checkFar, of: f.worker) { $0.checks[0].nextCheck = Date().addingTimeInterval(20 * 86400) }
        }
        inGoal("replaced", .replacingLead) { $0.ownerReplacementGeneration = 1 }
        inGoal("lead setup failed", .replacingLead, of: f.worker) { $0.ownerSetupError = "no" }
        inGoal("update pending", .undelivered) { $0.reviewState = "pending" }
        inGoal("update unconfirmed", .undelivered) { $0.reviewState = "unknown" }
        inGoal("moving", .moving) { $0.move = GoalMoveMark(moveID: "m", stage: .leaving, peerName: "box", peerHostID: "h", since: Date()) }
        // Snoozed with an end is as good as a check; under a paused goal it isn't.
        let open = c.state.goals![0]
        goal { $0.status = "snoozed"; $0.snoozedUntil = Date().addingTimeInterval(86400) }; XCTAssertEqual(kinds(f, f.lead), [])
        goal { $0.snoozedUntil = nil }; XCTAssertEqual(kinds(f, f.lead), waitsForUser ? [] : [.noNextCheck], "snoozed with no end")
        goal { $0.snoozedUntil = Date().addingTimeInterval(60) }; XCTAssertEqual(kinds(f, f.lead), [.checkSoon], "its snooze ends in a minute"); c.state.goals![0] = open
        var parent = Goal(managerID: f.manager, title: "Parent"); parent.status = "snoozed"; parent.background = true
        c.state.goals?.append(parent)
        inGoal("under a snoozed goal", .goal) { $0.parentGoalID = parent.id }
        c.state.goals?.removeLast()
        for (name, kind, change) in [("tasks", HibernationBlocker.Kind.ownWork, { c.claudeBackgroundTasks[f.lead] = ["shell"] }), ("schedule", .ownWork, { c.claudeWorkReports[f.lead]?.schedules = [ClaudeSchedule(id: "j")] }),
                                     ("unknown work", .workUnknown, { c.claudeWorkReports[f.lead]?.unknown = ["shell"] })] as [(String, HibernationBlocker.Kind, () -> Void)] {
            let report = c.claudeWorkReports[f.lead]
            check(name, nil, kind, change, undo: { c.claudeBackgroundTasks[f.lead] = nil; c.claudeWorkReports[f.lead] = report })
        }
        check("not connected", nil, .notConnected, { c.claudeReady.remove(f.lead) }, undo: { c.claudeReady.insert(f.lead) })
        check("older plugin", nil, .oldPlugin, { c.claudePluginFeatures[f.lead] = [] }, undo: { c.claudePluginFeatures[f.lead] = ["quiesce"] })
        check("starting a turn", nil, .notIdle, { c.claudeStartingTurns.insert(f.lead) }, undo: { c.claudeStartingTurns.remove(f.lead) })
        check("question", nil, .question, { c.attention.append(Attention(id: "a", wireID: "a", method: "claude/requestApproval", params: [:], sessionID: f.lead, generation: 0)) }, undo: { c.attention.removeAll() })
        check("dispatch", nil, .dispatching, { c.inFlight.insert(f.lead) }, undo: { c.inFlight.remove(f.lead) })
        check("review being sent", nil, .dispatching, { c.sendingReviewsTo.insert(f.lead) }, undo: { c.sendingReviewsTo.remove(f.lead) })
        check("model change", nil, .dispatching, { c.switchingModels.insert(f.lead) }, undo: { c.switchingModels.remove(f.lead) })
        check("work on its way", nil, .dispatching, { c.beginWork(f.lead) }, undo: { c.endWork(f.lead) })
        check("inbox wait", nil, .waiting, { c.waitingSessionIDs.insert(f.lead) }, undo: { c.waitingSessionIDs.remove(f.lead) })
        check("tool", nil, .tools, { c.executingTools[f.lead] = 1 }, undo: { c.executingTools[f.lead] = 0 })
        check("tool requested", nil, .tools, { c.claudeToolTasks.insert("claude:lead-thread:x") }, undo: { c.claudeToolTasks.removeAll() })
        check("restoring", nil, .restoring, { c.restoringSessionIDs = [f.lead] }, undo: { c.restoringSessionIDs = [] })
        check("queued", nil, .queued, { c.claudeQueued[f.lead] = "x" }, undo: { c.claudeQueued[f.lead] = nil })
        check("message", f.worker, .undelivered, { _ = try? c.sendMessage(from: f.lead, to: f.worker, text: "Look") }, undo: { c.state.supervisorUpdates = [] })
        check("message whose delivery was unknown", f.worker, .undelivered, { _ = try? c.sendMessage(from: f.lead, to: f.worker, text: "Look"); c.state.supervisorUpdates?[0].uncertainSends = 1 }, undo: { c.state.supervisorUpdates = [] })
        // A receipt whose outcome is unknown keeps nothing awake: what it carried is pending again (#406).
        let r = c.state.receipts.lastIndex { $0.sessionID == f.lead }!, before = c.state.receipts[r].state
        c.state.receipts[r].state = "Outcome unknown"; XCTAssertEqual(kinds(f, f.lead), []); c.state.receipts[r].state = before
        check("Restart lead", nil, .restarting, { c.restartingAgents.insert(f.lead) }, undo: { c.restartingAgents.remove(f.lead) })
        check("shown", nil, .viewed, { c.viewedTerminals = { [f.lead] } }, undo: { c.viewedTerminals = { [] } })
        check("nobody says what's shown", nil, .viewed, { c.viewedTerminals = nil }, undo: { c.viewedTerminals = { [] } })
        check("typed", nil, .typed, { c.terminalInputs[f.lead] = Date().addingTimeInterval(-3000) }, undo: { c.terminalInputs[f.lead] = nil })
        check("typed just now", nil, .recentlyActive, { c.terminalInputs[f.lead] = Date() }, undo: { c.terminalInputs[f.lead] = nil })
        check("closed just now", nil, .recentlyActive, { c.hibernation.lastViewed[f.lead] = Date() }, undo: { c.hibernation.lastViewed[f.lead] = nil })
        check("started just now", nil, .recentlyActive, { c.terminalStartedAt[f.lead] = Date() }, undo: { f.age([f.lead]) })
        // What was typed to the process before went with it.
        c.terminalInputs[f.lead] = Date().addingTimeInterval(-7000); XCTAssertEqual(kinds(f, f.lead), []); c.terminalInputs[f.lead] = nil
        // A key can have changed the mode; it's read from the history just before the stop then, and
        // the keyboard lock holds meanwhile.
        c.noteTerminalInput(f.lead, .key); XCTAssertFalse(kinds(f, f.lead).contains(.modeUnknown)); XCTAssertTrue(kinds(f, f.lead).contains(.typed))
    }

    func testItsFilesMustShowTheTurnsEnd() async throws {
        let f = try fixture(); try await f.settle()
        func refused(_ text: String, line: UInt = #line) async {
            do { try await f.c.hibernateNow(f.lead); XCTFail("hibernated", line: line) } catch { XCTAssertTrue(error.localizedDescription.contains(text), error.localizedDescription, line: line) }
            XCTAssertEqual(f.hangUps, [], line: line); XCTAssertFalse(f.session(f.lead).isHibernated, line: line); f.age([f.lead])
        }
        let saved = f.c.claudeTurnEndsDirectory(f.lead).appendingPathComponent("turn.json")
        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: saved); await refused("isn't recorded")
        try FileManager.default.removeItem(at: saved)
        let history = try Data(contentsOf: f.transcript(f.lead))
        // No turn_duration yet; something after it; no file.
        try Data(String(decoding: history, as: UTF8.self).split(separator: "\n").dropLast().joined(separator: "\n").utf8).write(to: f.transcript(f.lead)); await refused("history")
        try (history + Data("{\"type\":\"queue-operation\",\"operation\":\"enqueue\"}\n".utf8)).write(to: f.transcript(f.lead)); await refused("history")
        try (history + Data("{\"type\":\"user\",\"uuid\":\"x\",\"message\":{\"content\":\"more\"}}\n".utf8)).write(to: f.transcript(f.lead)); await refused("history")
        try FileManager.default.removeItem(at: f.transcript(f.lead)); await refused("history")
        try history.write(to: f.transcript(f.lead))
        let prompt = f.session(f.lead).claudeTurnPrompt
        f.c.state.sessions[f.index(f.lead)].claudeTurnPrompt = nil; await refused("history")
        f.c.state.sessions[f.index(f.lead)].claudeTurnPrompt = ClaudeTurnPrompt(turnID: "earlier", row: prompt!.row); await refused("history")
        f.c.state.sessions[f.index(f.lead)].claudeTurnPrompt = prompt
        await f.hibernate(f.lead)
    }

    // MARK: Reasons that stuck (phase 1.1)

    private func json(_ row: Object) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self) }
    private func skipNotice(_ plugin: String, _ hook: String) -> Object {
        ["type": "queue-operation", "operation": "enqueue", "content": "<task-notification>\n\(plugin): its \(hook) hook was skipped. \"managed-plugin\" runs first and sent the event on past it.\n</task-notification>"]
    }
    /// Scans until the attempt it starts has ended.
    private func scan(_ f: HibernationFixture) async {
        f.c.hibernation.nextScan = .distantPast; f.c.hibernationTick()
        await f.until("asked") { f.c.hibernation.stopping.isEmpty && f.c.hibernation.exiting.isEmpty }
    }
    private func whyNot(_ f: HibernationFixture, _ id: String) -> [String] { (f.c.hibernationInfo(f.session(id)) as? Object)?["why_not"] as? [String] ?? [] }

    /// Where a plugin above ymux's passes its hooks over, Claude Code 2.1.332 queues a notice that
    /// says so, once per process and hook: Stop's before the turn's `turn_duration`, Notification's a
    /// minute after the turn. Neither starts a turn; the next prompt takes them along (measured, x1).
    func testSkippedHookNoticesInTheHistoryDontKeepItAwake() async throws {
        let f = try fixture(); try await f.settle()
        let url = f.transcript(f.lead), row = try XCTUnwrap(f.session(f.lead).claudeTurnPrompt?.row)
        var lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        lines.insert(json(skipNotice("ymux", "classic.Stop")), at: lines.count - 1)
        lines += [json(skipNotice("ymux", "classic.Notification")), json(skipNotice("easel", "classic.Stop"))]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        XCTAssertEqual(ClaudeTurnHistory.end(of: row, in: url)?.answer, "Done.", "a lost turn's end is still found (#384)")
        await f.hibernate(f.lead)
        // Anything else queued after the answer still would start a turn.
        try await f.c.wake(f.lead); f.age([f.lead])
        try Data((try String(contentsOf: url, encoding: .utf8) + json(["type": "queue-operation", "operation": "enqueue", "content": "<task-notification>\n<task-id>b1</task-id>\n<status>killed</status>\n</task-notification>"]) + "\n").utf8).write(to: url)
        XCTAssertNil(ClaudeTurnHistory.end(of: row, in: url))
    }

    /// What its files said is in `why_not`, and is looked at again as soon as they change or a turn
    /// ends, not only five minutes later.
    func testAReasonFromItsFilesIsShownAndLookedAtAgainWhenTheyChange() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        let url = f.transcript(f.lead), history = try Data(contentsOf: url)
        let cut = Data((String(decoding: history, as: UTF8.self).split(separator: "\n").dropLast().joined(separator: "\n") + "\n").utf8)
        try cut.write(to: url)
        await scan(f)
        XCTAssertFalse(f.session(f.lead).isHibernated); XCTAssertEqual(f.hangUps, [])
        XCTAssertEqual(whyNot(f, f.lead), ["Claude Code's history doesn't show its last turn as finished."])
        XCTAssertEqual(f.log.components(separatedBy: "kept awake: transcript").count - 1, 1)
        await scan(f); XCTAssertEqual(f.hangUps, [], "not asked again while nothing changed")
        // The file changes.
        try history.write(to: url)
        await scan(f)
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertEqual(whyNot(f, f.lead), [])

        // Again after a wake; this time a turn ends.
        try await c.wake(f.lead); f.age([f.lead])
        let woken = try Data(contentsOf: url)
        try Data((String(decoding: woken, as: UTF8.self).split(separator: "\n").dropLast().joined(separator: "\n") + "\n").utf8).write(to: url)
        await scan(f); XCTAssertFalse(f.session(f.lead).isHibernated)
        XCTAssertEqual(whyNot(f, f.lead), ["Claude Code's history doesn't show its last turn as finished."])
        try await c.send(f.lead, text: "More")
        await f.until("turn") { f.session(f.lead).activity == "Idle" && f.session(f.lead).reportedTurnStatus == "completed" && f.texts(f.lead) == ["More"] }
        // Idle for an hour since, but nothing else is reset.
        let then = Date().addingTimeInterval(-3600)
        c.state.sessions[f.index(f.lead)].updatedAt = then; c.terminalStartedAt[f.lead] = then; c.turnStartedAt[f.lead] = then.addingTimeInterval(-1)
        for i in c.state.receipts.indices { c.state.receipts[i].time = then }
        c.state.supervisorUpdates = []; c.state.goals![0].reviewState = "none"; c.state.goals![0].reviewEvents = []
        await scan(f)
        XCTAssertTrue(f.session(f.lead).isHibernated, "\(c.hibernationBlockers(f.lead).map(\.reason)) \(whyNot(f, f.lead))")
    }

    /// A turn Claude Code ended with an API error (a 401, say) has ended; its history shows the error last.
    func testATurnThatEndedWithAnAPIErrorHasEnded() async throws {
        let f = try fixture(); f.turnEnd = .apiError; try await f.settle([f.lead])
        XCTAssertEqual(f.session(f.lead).reportedTurnStatus, "failed")
        XCTAssertEqual(f.c.hibernationBlockers(f.lead).map(\.reason), [])
        await f.hibernate(f.lead)
        // Not when anything follows the error in the history.
        try await f.c.wake(f.lead); f.age([f.lead])
        let url = f.transcript(f.lead)
        try Data((try String(contentsOf: url, encoding: .utf8) + json(["type": "queue-operation", "operation": "enqueue", "content": "next"]) + "\n").utf8).write(to: url)
        do { try await f.c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("history"), error.localizedDescription) }
    }

    /// #503: the turn event has no error text; the alert and the result take it from the history.
    func testAnAPIErrorTurnShowsTheErrorText() async throws {
        let f = try fixture(); f.turnEnd = .apiError; try await f.settle([f.lead])
        let lead = f.session(f.lead)
        XCTAssertEqual(lead.reportedTurnStatus, "failed")
        XCTAssertEqual(lead.latestOutput, "Claude Code ended with an API error: Please run /login · API Error: 401")
        XCTAssertEqual(WorkspaceView.failureMessage(lead.lastOutcome), ": Please run /login · API Error: 401")
    }

    /// Not a refusal, which the history doesn't show as an ended turn, nor an interrupted one,
    /// which may have left a tool waiting.
    func testRefusedAndInterruptedTurnsStillKeepItAwake() async throws {
        let f = try fixture(); f.turnEnd = .refusal; try await f.settle([f.lead])
        XCTAssertEqual(f.session(f.lead).reportedTurnStatus, "failed")
        do { try await f.c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("history"), error.localizedDescription) }
        let g = try fixture(); g.turnEnd = .interrupted; try await g.settle([g.lead])
        XCTAssertEqual(g.session(g.lead).reportedTurnStatus, "interrupted")
        XCTAssertEqual(g.c.hibernationBlockers(g.lead).first?.reason, "Its last turn didn't finish.")
        // A failed turn whose history ends in a tool call isn't one that ended with an error.
        let h = try fixture(); h.turnEnd = .apiError; try await h.settle([h.lead])
        let url = h.transcript(h.lead)
        var lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        lines[lines.count - 1] = json(["type": "assistant", "uuid": "a", "message": ["model": "m", "stop_reason": "tool_use", "content": [["type": "tool_use", "name": "Bash", "id": "t"]]]])
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        do { try await h.c.hibernateNow(h.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("history"), error.localizedDescription) }
    }

    /// A lead that hasn't taken a turn yet (a replacement, say) isn't resumed: it was started with
    /// `--session-id`, and saying its turn didn't finish would be wrong.
    func testALeadThatHasntTakenATurnSaysSo() async throws {
        let f = try fixture()
        try await f.c.ensureTerminalCLI(f.lead)
        await f.until("connected") { f.c.claudeReady.contains(f.lead) }
        f.age([f.lead])
        XCTAssertNil(f.session(f.lead).reportedTurnID)
        XCTAssertEqual(f.c.hibernationBlockers(f.lead).first?.reason, "It hasn't taken a turn yet.")
        XCTAssertEqual(whyNot(f, f.lead).first, "It hasn't taken a turn yet.")
    }

    // MARK: Going down

    func testHibernatingKeepsTheAgentIdleAndSavesBeforeTheStop() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        let before = f.session(f.lead), phase = c.phase(of: c.state.goals![0]), group = c.goalGroup(c.state.goals![0])
        var savedAtStop = false
        c.fakeTerminals.onHangUp = { id in
            // What a crash right here would leave.
            c.flushSaves()
            var db: OpaquePointer?, statement: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(c.directory.appendingPathComponent("ymux.sqlite").path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT data FROM items WHERE data LIKE '%hibernatedAt%'", -1, &statement, nil), SQLITE_OK)
            while sqlite3_step(statement) == SQLITE_ROW { savedAtStop = savedAtStop || String(cString: sqlite3_column_text(statement, 0)).contains(f.lead) }
            sqlite3_finalize(statement); sqlite3_close(db)
            f.hangUps.append(id); c.terminalEnded(id, exit: nil)
        }
        await f.hibernate(f.lead)
        XCTAssertEqual(f.hangUps, [f.lead]); XCTAssertEqual(f.stops, [], "only hung up"); XCTAssertTrue(savedAtStop)
        let after = f.session(f.lead)
        XCTAssertEqual(after.activity, "Idle"); XCTAssertEqual(after.lastOutcome, before.lastOutcome); XCTAssertEqual(after.latestOutput, before.latestOutput)
        XCTAssertEqual(after.threadID, before.threadID); XCTAssertEqual(after.revision, before.revision); XCTAssertEqual(after.updatedAt, before.updatedAt)
        XCTAssertFalse(c.claudeReady.contains(f.lead)); XCTAssertFalse(c.embeddedAttachments.contains(f.lead))
        XCTAssertEqual(c.phase(of: after), .idle); XCTAssertEqual(c.phase(of: c.state.goals![0]), phase); XCTAssertEqual(c.goalGroup(c.state.goals![0]), group)
        XCTAssertNil(c.attentionNote(c.state.goals![0])); XCTAssertTrue(c.view.backgroundProblems(c.state.goals![0]).isEmpty)
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, f.lead); XCTAssertTrue(c.goalOwnerHasSettled(after))
        XCTAssertFalse(c.view.attachesTerminalWhenShown(after)); XCTAssertTrue(c.view.attachesTerminalWhenShown(f.session(f.worker)))
        XCTAssertEqual(c.hibernationBlockers(f.lead), [])
        XCTAssertNotNil(object(c.sessionInfo(after)["hibernated"])["since"]); XCTAssertEqual(object(c.sessionInfo(f.session(f.worker))["hibernated"])["why_not"] as? [String], [])
        XCTAssertTrue(f.log.contains("\(f.lead.prefix(8)) hibernated; its process exited"), f.log)
    }

    func testWhatChangesWhileThePluginIsAskedKeepsItAwake() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        let changes: [(String, (String) -> Void, () -> Void)] = [
            ("a reply", { _ in try? c.postGoalLedgerReply(f.goal, text: "Also check this") }, { c.state.supervisorUpdates = []; c.state.goals![0].reviewState = "none"; c.state.goals![0].reviewEvents = []; c.state.goals![0].workState = "external" }),
            ("a message", { id in _ = try? c.sendMessage(from: f.manager, to: id, text: "x") }, { c.state.supervisorUpdates = [] }),
            ("a dispatch", { id in c.inFlight.insert(id) }, { c.inFlight.remove(f.lead) }),
            ("a turn", { id in c.state.sessions[f.index(id)].activeTurn = "t" }, { c.state.sessions[f.index(f.lead)].activeTurn = nil }),
            ("a key", { id in c.noteTerminalInput(id, .text) }, { c.terminalInputs = [:]; c.terminalKeys = [:] }),
            ("a click on the agent", { id in c.viewedTerminals = { [id] } }, { c.viewedTerminals = { [] } }),
            ("a question", { id in c.attention.append(Attention(id: "a", wireID: "a", method: "claude/requestApproval", params: [:], sessionID: id, generation: 0)) }, { c.attention = [] }),
            ("a task", { id in c.claudeBackgroundTasks[id] = ["shell"] }, { c.claudeBackgroundTasks = [:] }),
            ("work wanted", { id in _ = c.readyForDelivery(id) }, {}),
            ("the setting", { _ in c.state.settings.hibernateIdleAgents = false }, { c.state.settings.hibernateIdleAgents = nil }),
            ("a command", { id in c.claudeCommands[id, default: []].append(["id": "other", "operation": "unanswered"]) }, { c.claudeCommands[f.lead]?.removeAll { string($0["id"]) == "other" } })
        ]
        for (name, change, undo) in changes {
            f.released = []
            var done = false
            f.onQuiesce = { id in if !done { done = true; change(id) } }
            c.hibernation.nextScan = .distantPast; c.state.sessions[f.index(f.worker)].archived = true
            c.hibernationTick()
            // A command that's never answered holds the release up too, for its 15 s.
            await f.until(name, 20) { done && c.hibernation.stopping.isEmpty }
            XCTAssertFalse(f.session(f.lead).isHibernated, name); XCTAssertEqual(f.hangUps, [], name); XCTAssertTrue(f.connected.contains(f.lead), name)
            undo(); f.onQuiesce = nil
            // Its release waits behind the command, and the hold ends by itself.
            if name != "a command" { await f.until("release after " + name) { f.released.contains(f.lead) } }
            f.age([f.lead])
            XCTAssertEqual(kinds(f, f.lead), [], name)
        }
        XCTAssertTrue(c.state.sessions.allSatisfy { $0.hibernatedAt == nil })
        await f.hibernate(f.lead)
    }

    // MARK: The mode from the history (source 1), and Claude Code's schedule list (source 2)

    private func history(_ f: HibernationFixture, _ id: String, _ rows: [Object]) throws {
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }.joined()
        let handle = try FileHandle(forWritingTo: f.transcript(id)); _ = try handle.seekToEnd(); try handle.write(contentsOf: Data(lines.utf8)); try handle.close()
    }
    /// The `--permission-mode` a start of the lead would pass.
    private func passed(_ f: HibernationFixture, history: ClaudeModeHistory.Reading? = nil) throws -> String? {
        let plugin = f.c.claudePlugins[f.lead]; defer { f.c.claudePlugins[f.lead] = plugin }
        f.c.claudePlugins[f.lead] = f.c.directory.appendingPathComponent("x")
        let a = try f.c.claudeArguments(f.session(f.lead), history: history); return a.firstIndex(of: "--permission-mode").map { a[$0 + 1] }
    }

    func testAnOrdinaryResumeTakesTheModeItsHistoryEndedIn() async throws {
        let f = try fixture(); try await f.settle([f.lead])
        func read(_ mode: String, changing: Bool = false) -> ClaudeModeHistory.Reading { .init(mode: mode, changing: changing) }
        // Where Stop is skipped, nothing is saved.
        f.c.state.sessions[f.index(f.lead)].claudePermissionMode = nil
        XCTAssertEqual(f.session(f.lead).claudeQuietSincePrompt, true, "its prompts began with nothing typed since")
        XCTAssertNil(try passed(f), "nothing read: as before")
        XCTAssertEqual(try passed(f, history: read("default")), "default")
        XCTAssertEqual(try passed(f, history: read("plan")), "plan")
        XCTAssertNil(try passed(f, history: read("default", changing: true)), "a mode tool after it")
        for mode in ["acceptEdits", "dontAsk", "bypassPermissions", "auto"] { XCTAssertNil(try passed(f, history: read(mode)), mode) }
        // With Stop's saved mode they must agree.
        f.c.state.sessions[f.index(f.lead)].claudePermissionMode = ClaudePermissionMode(threadID: "lead-thread", mode: "default")
        XCTAssertEqual(try passed(f, history: read("default")), "default")
        XCTAssertNil(try passed(f, history: read("plan")))
        XCTAssertEqual(try passed(f, history: read("default", changing: true)), "default", "Stop saw that turn's end")
        XCTAssertEqual(try passed(f), "default", "nothing read: Stop's, as before")
        // A key since its last prompt: an earlier process that didn't end on SIGHUP didn't write what it changed.
        f.c.noteTerminalInput(f.lead, .key)
        XCTAssertNil(f.session(f.lead).claudeQuietSincePrompt)
        XCTAssertNil(try passed(f, history: read("default")))
        // Its next prompt writes the mode again.
        try await f.c.send(f.lead, text: "Next"); await f.until("its turn") { f.session(f.lead).claudeQuietSincePrompt == true }
        XCTAssertEqual(f.session(f.lead).claudeQuietSincePrompt, true)
        f.c.state.sessions[f.index(f.lead)].claudePermissionMode = nil
        XCTAssertEqual(try passed(f, history: read("plan")), "plan")
        // Kept with the session: a session from before this version isn't known to be quiet.
        try await f.restart()
        XCTAssertEqual(f.session(f.lead).claudeQuietSincePrompt, true)
        // Read from its history as it's started.
        try history(f, f.lead, [pm(f, f.lead, "plan")])
        let reading = await f.c.claudeModeHistory(f.lead)
        XCTAssertEqual(reading?.reading, read("plan")); XCTAssertEqual(reading?.thread, f.session(f.lead).threadID)
    }
    private func pm(_ f: HibernationFixture, _ id: String, _ mode: String) -> Object { ["type": "permission-mode", "permissionMode": mode, "sessionId": f.session(id).threadID] }

    func testWhereStopIsSkippedTheModeComesFromTheHistory() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        // Stop didn't say: nothing in the history either.
        c.state.sessions[f.index(f.lead)].claudePermissionMode = nil
        XCTAssertEqual(kinds(f, f.lead), [], "read just before the stop")
        do { try await c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("isn't known"), error.localizedDescription) }
        // The history says default: that's the mode it's woken in.
        try history(f, f.lead, [pm(f, f.lead, "default")]); f.age([f.lead])
        await f.until("released") { c.claudeCommands[f.lead]?.isEmpty != false }
        try await c.hibernateNow(f.lead)
        XCTAssertEqual(f.session(f.lead).claudePermissionMode?.mode, "default")
        XCTAssertEqual(try passed(f), "default")
        // A tool after the row may have changed it: not known.
        try await c.wake(f.lead)
        try history(f, f.lead, [pm(f, f.lead, "default"), ["type": "assistant", "message": ["content": [["type": "tool_use", "name": "EnterPlanMode"]]]]])
        try await f.start([f.lead]); f.age([f.lead])
        c.state.sessions[f.index(f.lead)].claudePermissionMode = nil
        do { try await c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("isn't known")) }
        // Stop and the history disagree: not known.
        try history(f, f.lead, [pm(f, f.lead, "acceptEdits")]); f.age([f.lead])
        c.state.sessions[f.index(f.lead)].claudePermissionMode = ClaudePermissionMode(threadID: "lead-thread", mode: "default")
        await f.until("released") { c.claudeCommands[f.lead]?.isEmpty != false }
        do { try await c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("doesn't agree"), error.localizedDescription) }
        XCTAssertFalse(f.session(f.lead).isHibernated)
    }

    func testTheRowWrittenAtTheExitIsTheModeItsWokenIn() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        // Claude Code writes the mode it ends in as it exits on SIGHUP.
        c.fakeTerminals.onHangUp = { [weak f] id in guard let f else { return }; try? self.history(f, id, [self.pm(f, id, "plan")]); f.hangUps.append(id); c.terminalEnded(id, exit: nil) }
        try await c.hibernateNow(f.lead)
        await f.until("noted") { f.session(f.lead).claudePermissionMode?.mode == "plan" }
        XCTAssertTrue(f.log.contains("its permission mode at exit was plan, not default"), f.log)
        XCTAssertEqual(try passed(f), "plan")
    }

    func testAutoIsPassedOnlyWhenWakingAHibernatedAgent() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        c.state.sessions[f.index(f.lead)].claudePermissionMode = ClaudePermissionMode(threadID: "lead-thread", mode: "auto")
        func mode() throws -> String? { try passed(f) }
        XCTAssertNil(try mode(), "an ordinary resume leaves auto to Claude Code, as before")
        try await c.hibernateNow(f.lead)
        XCTAssertEqual(try mode(), "auto")
        for other in ["acceptEdits", "dontAsk", "bypassPermissions"] {
            c.state.sessions[f.index(f.lead)].claudePermissionMode?.mode = other; XCTAssertNil(try mode(), other)
        }
    }

    func testEarlierTurnsAreSettledByClaudeCodesOwnList() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        c.claudeWorkReports[f.lead]?.unknown = [ClaudeSessionWork.unfollowed]
        c.claudePluginFeatures[f.lead] = ["quiesce"]
        XCTAssertEqual(kinds(f, f.lead), [.workUnknown], "an older plugin can't ask")
        c.claudePluginFeatures[f.lead] = ["quiesce", "cronList"]
        XCTAssertEqual(kinds(f, f.lead), [])
        // The plugin asked; the list wasn't to be had.
        f.quiesce["unknown"] = [ClaudeSessionWork.unfollowed]
        do { try await c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("earlier turns")) }
        // It was: empty.
        f.quiesce["unknown"] = [String](); f.age([f.lead])
        await f.until("released") { c.claudeCommands[f.lead]?.isEmpty != false }
        try await c.hibernateNow(f.lead); XCTAssertTrue(f.session(f.lead).isHibernated)
    }

    func testHibernateNowWorksOnTheAgentOnScreen() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        c.viewedTerminals = { [f.lead] }
        for _ in 0..<3 { c.hibernation.nextScan = .distantPast; c.hibernationTick() }
        XCTAssertFalse(f.session(f.lead).isHibernated)
        XCTAssertNil(c.hibernateNowBlocker(f.lead))
        try await c.hibernateNow(f.lead); XCTAssertTrue(f.session(f.lead).isHibernated)
        // Not within seconds of its turn, and not with the setting off.
        try await c.wake(f.lead); XCTAssertNotNil(c.hibernateNowBlocker(f.lead))
        f.age([f.lead], 11); await f.until("settled") { c.hibernateNowBlocker(f.lead) == nil }
        c.state.settings.hibernateIdleAgents = false; XCTAssertTrue(c.hibernateNowBlocker(f.lead)?.contains("Settings") == true)
        // Resume always works.
        c.state.settings.hibernateIdleAgents = nil; try await c.hibernateNow(f.lead); c.state.settings.hibernateIdleAgents = false
        try await c.wake(f.lead); XCTAssertFalse(f.session(f.lead).isHibernated)
    }

    func testThePluginsAnswerDecides() async throws {
        let f = try fixture(); try await f.settle()
        let whole = f.quiesce
        for (key, value) in [("idle", false), ("draft", "half a thought"), ("draft", NSNull()), ("compacting", true), ("queued", 1), ("surfaces", ["terminal", "remote"]), ("runningTools", 1), ("tasks", ["shell"]), ("unknown", ["shell"])] as [(String, Any)] {
            f.quiesce = whole; f.quiesce[key] = value is NSNull ? nil : value
            do { try await f.c.hibernateNow(f.lead); XCTFail("\(key): hibernated") } catch {}
            XCTAssertFalse(f.session(f.lead).isHibernated, key); XCTAssertEqual(f.hangUps, [], key); f.age([f.lead])
            await f.until("released") { f.c.claudeCommands[f.lead]?.isEmpty != false && !f.released.isEmpty }; f.released = []
        }
        f.quiesce = whole
        await f.hibernate(f.lead)
    }

    func testNotSavedMeansNotStopped() async throws {
        let f = try fixture(); try await f.settle()
        f.c.flushSaves()
        sql(f, "CREATE TRIGGER fail_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END")
        do { try await f.c.hibernateNow(f.lead); XCTFail("hibernated") } catch { XCTAssertTrue(error.localizedDescription.contains("couldn't save"), error.localizedDescription) }
        XCTAssertNil(f.session(f.lead).hibernatedAt); XCTAssertEqual(f.hangUps, []); XCTAssertTrue(f.connected.contains(f.lead))
        await f.until("released") { f.released == [f.lead] }
        sql(f, "DROP TRIGGER fail_save"); f.age([f.lead])
        await f.hibernate(f.lead)
    }

    func testIdleAgentsGoDownOneAtATimeTheLongestIdleFirst() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        f.age([f.worker], 7200); f.age([f.lead], 3600)
        c.hibernationTick()
        XCTAssertEqual(Array(c.hibernation.stopping.keys), [f.worker])
        c.hibernation.nextScan = .distantPast; c.hibernationTick()
        XCTAssertEqual(Array(c.hibernation.stopping.keys), [f.worker], "one at a time")
        await f.until("worker") { f.session(f.worker).isHibernated && c.hibernation.exiting.isEmpty }
        c.hibernation.nextScan = .distantPast; c.hibernationTick()
        await f.until("lead") { f.session(f.lead).isHibernated }
        XCTAssertEqual(f.hangUps, [f.worker, f.lead]); XCTAssertEqual(f.mostAtOnce, 1)
        XCTAssertFalse(f.session(f.manager).isHibernated)
    }

    func testAnAgentThatIsntReadyYetIsTriedAgainLater() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        f.quiesce["draft"] = "x"; var asked = 0; f.onQuiesce = { _ in asked += 1 }
        for _ in 0..<5 { c.hibernation.nextScan = .distantPast; c.hibernationTick(); await f.until("attempt") { c.hibernation.stopping.isEmpty } }
        XCTAssertEqual(asked, 1, "not again every few seconds")
        XCTAssertEqual(f.log.components(separatedBy: "kept awake: draft").count, 2, "and logged once")
        f.quiesce["draft"] = ""
        c.hibernation.retryAfter = [:]
        await f.until("hibernated") { c.hibernation.nextScan = .distantPast; c.hibernationTick(); return f.session(f.lead).isHibernated }
    }

    func testAProcessThatDoesntExitIsntKilledAndHoldsTheOthersBack() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        c.hibernation.exitWait = 0.2; c.agentExitWait = 0.2
        // A process of this session that outlives the hang-up.
        let stubborn = Process(); stubborn.executableURL = URL(fileURLWithPath: "/bin/sleep"); stubborn.arguments = ["60"]; try stubborn.run()
        defer { if stubborn.isRunning { stubborn.terminate() } }
        AgentProcess.record(stubborn.processIdentifier, prefix: c.agentProcessFolder(f.session(f.worker)).appendingPathComponent(UUID().uuidString + ".").path)
        await f.hibernate(f.worker)
        await f.until("noticed") { c.lingeringProcesses() == [f.worker] }
        XCTAssertTrue(stubborn.isRunning); XCTAssertTrue(f.log.contains("hasn't exited") && f.log.contains("isn't killed"))
        c.hibernation.nextScan = .distantPast; c.hibernationTick()
        XCTAssertTrue(c.hibernation.stopping.isEmpty, "no other one while it's there")
        // Nor is another started on its conversation; the real launch path waits for it.
        do { try await c.waitForEarlierAgentProcesses(f.worker); XCTFail("started a second one") } catch { XCTAssertTrue(error.localizedDescription.contains("hasn't exited")) }
        stubborn.terminate(); stubborn.waitUntilExit()
        c.hibernation.nextScan = .distantPast; c.hibernationTick()
        await f.until("the lead follows") { f.session(f.lead).isHibernated }
        XCTAssertTrue(f.log.contains("its earlier process is gone"))
    }

    // MARK: Every way to wake one

    private func down(_ f: HibernationFixture) async throws { try await f.settle(); await f.hibernate(f.lead); await f.hibernate(f.worker); f.launches = []; f.delivered = [] }

    func testAReplyWakesTheLeadAndReachesItOnce() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.launchDelay = 100_000_000
        try c.postGoalLedgerReply(f.goal, text: "Please also check the docs")
        await f.until("waking") { c.wakingSessionIDs == [f.lead] }
        // Until it's connected nothing is being sent.
        XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        XCTAssertFalse(c.state.receipts.contains { $0.sessionID == f.lead && $0.state == "Requested" })
        for _ in 0..<5 { await f.tick() }
        await f.until("delivered") { f.texts(f.lead).count == 1 && f.session(f.lead).activeTurn == nil }
        for _ in 0..<5 { await f.tick() }
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertEqual(f.texts(f.lead).count, 1); XCTAssertTrue(f.texts(f.lead)[0].contains("Please also check the docs"))
        XCTAssertNil(f.session(f.lead).hibernatedAt); XCTAssertTrue(f.session(f.worker).isHibernated, "nothing for the worker")
        XCTAssertTrue(f.log.contains("\(f.lead.prefix(8)) awake after"))
    }

    func testAReviewCommentWakesTheLead() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        var update = SupervisorUpdate(sourceID: "human", managerID: f.lead, kind: "Review comment", detail: "On Store.swift line 5: why this?"); update.goalID = f.goal
        c.state.supervisorUpdates = [update]
        c.queueGoalReview(f.goal, reason: "Review comment from the user")
        c.scheduleGoalWork(f.goal)
        await f.until("waking") { c.wakingSessionIDs.contains(f.lead) }
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        await f.ticking("delivered") { !f.texts(f.lead).isEmpty }
        XCTAssertEqual(f.launches, [f.lead])
    }

    func testAPhoneReplyIsAReply() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        let host = HostService(model: c, ymuxVersion: "test"), request = UUID().uuidString
        for _ in 0..<2 { _ = try host.reply(.init(goalID: f.goal, text: "From the phone", requestID: request)) }
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        XCTAssertTrue(f.texts(f.lead)[0].contains("From the phone")); XCTAssertEqual(f.launches, [f.lead])
    }

    // MARK: Leads waiting for the user (phase a)

    /// Down, with its goal waiting for the user.
    private func waitingFixture() async throws -> HibernationFixture {
        let f = try HibernationFixture(waitsForUser: true); addTeardownBlock { @MainActor in f.tearDown() }
        try await down(f); return f
    }

    /// Whatever the user does to answer reaches the hibernated lead once, after it's connected, and
    /// nothing is marked as being sent before that.
    func testEveryWayTheUserAnswersReachesAHibernatedLeadOnce() async throws {
        let ways: [(String, String, (HibernationFixture) async throws -> Void)] = [
            ("reply", "Merged it, thanks", { f in try f.c.postGoalLedgerReply(f.goal, text: "Merged it, thanks") }),
            ("reply to the action", "Not yet: CI is red", { f in try f.c.postGoalLedgerReply(f.goal, text: "Not yet: CI is red", action: "Review the pull request") }),
            ("action done", "Review the pull request", { f in try f.c.completeHumanAction(f.goal, action: "Review the pull request") }),
            ("review comment", "goal reconciliation", { f in
                // As `queueReviewMessage` does: the goal is the agent's again, then the comment goes in its inbox.
                f.c.activateGoalForFeedback(f.goal, userFeedbackAt: Date())
                var update = SupervisorUpdate(sourceID: "human", managerID: f.lead, kind: "Review comment", detail: "On Store.swift line 5: why this?"); update.goalID = f.goal
                f.c.state.supervisorUpdates = [update]; f.c.queueGoalReview(f.goal, reason: "Review comment from the user"); f.c.scheduleGoalWork(f.goal) }),
            ("phone reply, sent twice", "From the phone", { f in
                let host = HostService(model: f.c, ymuxVersion: "test"), request = UUID().uuidString
                for _ in 0..<2 { _ = try host.reply(.init(goalID: f.goal, text: "From the phone", requestID: request)) } }),
            ("phone action done", "Review the pull request", { f in
                let host = HostService(model: f.c, ymuxVersion: "test")
                _ = try host.completeAction(.init(goalID: f.goal, action: "Review the pull request", requestID: UUID().uuidString)) }),
            ("the phone's own words (#396)", "Check the CI log", { f in _ = try await f.c.promptSession(f.lead, text: "Check the CI log") }),
            ("its own panel", "Look again", { f in try await f.c.send(f.lead, text: "Look again") }),
        ]
        for (name, needle, answer) in ways {
            let f = try await waitingFixture(), c = f.c
            f.launchDelay = 50_000_000
            // A review comment waits in its inbox, where the goal's review prompt points.
            let comment = { c.state.supervisorUpdates?.first { $0.kind == "Review comment" } }
            let watch = Task { @MainActor in
                // Until it's connected nothing is being sent.
                while !Task.isCancelled {
                    if !c.claudeReady.contains(f.lead) {
                        XCTAssertFalse(c.state.goals![0].reviewState == "sending" || c.state.supervisorUpdates?.contains { $0.delivery == "sending" } == true, name)
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            try await answer(f)
            // What carries the user's words; the fixture's lead records no next step, so ymux's own
            // check of a stalled goal may follow it.
            let answers = { f.texts(f.lead).filter { $0.contains(needle) } }
            await f.ticking(name) { answers().count >= 1 && f.session(f.lead).activeTurn == nil }
            if comment() != nil {
                // Read there, not in the prompt; until then it keeps the lead awake.
                XCTAssertEqual(comment()?.delivery, "pending", name); XCTAssertTrue(c.hibernationBlockers(f.lead).contains { $0.kind == .undelivered }, name)
            }
            for _ in 0..<5 { await f.tick() }
            watch.cancel()
            XCTAssertEqual(f.launches, [f.lead], name); XCTAssertEqual(comment() == nil ? answers().count : 1, 1, "\(name): \(f.texts(f.lead).map { String($0.prefix(200)) })")
            XCTAssertTrue(f.texts(f.lead).first?.contains(needle) == true, "\(name): first \(f.texts(f.lead))")
            XCTAssertTrue(f.session(f.worker).isHibernated, "\(name): nothing for the worker")
            XCTAssertFalse(f.session(f.lead).isHibernated, name)
        }
    }

    /// Typing a reply to a goal starts its hibernated lead, so that it's connected by the time the
    /// reply is sent; nothing else is sent to it, and the reply goes out once.
    func testTypingAReplyStartsItsHibernatedLeadAhead() async throws {
        let f = try await waitingFixture(), c = f.c
        c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft(text: "M"))
        await f.until("started") { c.claudeReady.contains(f.lead) && !f.session(f.lead).isHibernated }
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertTrue(f.session(f.worker).isHibernated)
        for _ in 0..<3 { await f.tick() }
        XCTAssertEqual(f.delivered.count, 0, "typing sends nothing")
        // Typing on, and the reply itself.
        c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft(text: "Merged"))
        try c.postGoalLedgerReply(f.goal, text: "Merged")
        await f.ticking("delivered") { f.texts(f.lead).contains { $0.contains("Merged") } }
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertEqual(f.texts(f.lead).filter { $0.contains("Merged") }.count, 1)
        // Its lead asks the user again, once ymux's own follow-up of the stalled goal is over.
        await f.ticking("settled") { f.session(f.lead).activeTurn == nil && c.state.goals![0].reviewState == "none" && !c.inFlight.contains(f.lead) && !c.sendingReviewsTo.contains(f.lead) }
        c.state.goals![0].workState = "human"
        await f.until("nothing on its way") { !c.hibernationBlockers(f.lead).contains { $0.kind == .dispatching } }
        // Only the first character of a draft, and only for a hibernated lead of an open goal.
        f.age([f.lead]); await f.hibernate(f.lead); f.launches = []
        c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft(text: "", action: "Review the pull request"))
        c.ledgerDrafts[f.goal] = GoalLedgerDraft(text: "Half")
        c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft(text: "Half a thought"))
        for _ in 0..<3 { await f.tick() }
        XCTAssertEqual(f.launches, [], "a draft that was there already")
        c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft()); c.state.goals![0].status = "done"
        c.stageGoalLedgerDraft(f.goal, draft: GoalLedgerDraft(text: "x"))
        for _ in 0..<3 { await f.tick() }
        XCTAssertEqual(f.launches, [], "a finished goal")
    }

    /// What its mark says: the user's reply resumes the lead of a goal waiting for them; anything
    /// else resumes when there's work, as before.
    func testAHibernatedLeadWaitingForYouSaysYourReplyResumesIt() async throws {
        let f = try await waitingFixture()
        XCTAssertEqual(f.c.view.hibernationNote(f.session(f.lead)), "Hibernated just now to free memory. Your reply resumes it.")
        XCTAssertEqual(f.c.view.hibernationNote(f.session(f.worker)), "Hibernated just now to free memory. It resumes when there's work.")
        let g = try fixture(); try await down(g)
        XCTAssertEqual(g.c.view.hibernationNote(g.session(g.lead)), "Hibernated just now to free memory. It resumes when there's work.")
        XCTAssertEqual(WorkspaceView.hibernationNote(since: Date().addingTimeInterval(-7200), waitsForYou: true), "Hibernated 2 h ago to free memory. Your reply resumes it.")
    }

    func testADeliveredMessageIsMarkedAsBeingSentOnlyOnceItIsAwake() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.turnTime = 30_000_000
        var seen: [String] = []
        let watch = Task { @MainActor in while !Task.isCancelled { if let d = c.state.supervisorUpdates?.first(where: { $0.kind == "Message" })?.delivery, seen.last != d { seen.append(d + (f.session(f.worker).isHibernated ? " hibernated" : "")) ; if seen.count > 1, seen[seen.count - 2] == seen.last { seen.removeLast() } }; try? await Task.sleep(nanoseconds: 500_000) } }
        _ = try await c.deliverMessage(from: f.lead, to: f.worker, text: "Look")
        watch.cancel()
        XCTAssertEqual(seen.first, "pending hibernated"); XCTAssertFalse(seen.contains("sending hibernated"), "\(seen)"); XCTAssertTrue(seen.contains("sending"), "\(seen)")
        XCTAssertEqual(c.state.supervisorUpdates?.first { $0.kind == "Message" }?.delivery, "delivered")
    }

    func testADueCheckWakesTheLead() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.state.goals![0].checks[0].nextCheck = Date().addingTimeInterval(-1)
        await f.tick()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        await f.tick(); XCTAssertEqual(f.texts(f.lead).count, 1); XCTAssertEqual(f.launches, [f.lead])
    }

    func testAWatchedIssueOrPullRequestWakesTheLeadWithTheChange() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.queueGoalReview(f.goal, reason: "Watched issues in o/r changed: new #7", evidence: true)
        await f.tick(); await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        XCTAssertEqual(f.launches, [f.lead])
    }

    func testAMessageFromAnotherSessionWakesItsRecipient() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        // From a peer or a report: pending, then idle mail.
        let result = try await c.deliverMessage(from: f.worker, to: f.lead, text: "The build is green")
        XCTAssertEqual(result["status"] as? String, "queued")
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        await f.tick(); XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"], "until it's connected")
        await f.until("awake") { !f.session(f.lead).isHibernated }
        await f.tick(); await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        await f.tick(); XCTAssertEqual(f.texts(f.lead).filter { $0.contains("The build is green") }.count, 1); XCTAssertEqual(f.launches, [f.lead])
    }

    func testAManagersMessageStartsItsReportsTurnAlsoWithDeliveryNow() async throws {
        for delivery in ["auto", "now"] {
            let f = try fixture(), c = f.c; try await down(f)
            f.launchDelay = 50_000_000
            let result = Task { try await c.deliverMessage(from: f.lead, to: f.worker, text: "Stop and look", delivery: delivery) }
            await f.until("waking") { c.wakingSessionIDs.contains(f.worker) }
            XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"], "saved, not being sent")
            // The maintenance loop sees the same message meanwhile.
            for _ in 0..<5 { await f.tick() }
            let status = try await result.value["status"] as? String
            await f.tick(); await f.until("delivered") { !f.texts(f.worker).isEmpty && f.session(f.worker).activeTurn == nil }
            await f.tick()
            XCTAssertEqual(f.texts(f.worker).filter { $0.contains("Stop and look") }.count, 1, "\(delivery) \(status ?? "-")"); XCTAssertEqual(f.launches.filter { $0 == f.worker }.count, 1)
        }
    }

    func testAnInstructionWakesTheWorker() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        let result = await c.executeTool(id: "1", params: ["threadId": "lead-thread", "callId": "call-1", "tool": "ymux_send_instruction", "arguments": ["session_id": f.worker, "instruction": "Read the report", "expected_revision": f.session(f.worker).revision]])
        XCTAssertEqual(result["success"] as? Bool, true, "\(result)")
        XCTAssertEqual(f.launches, [f.worker]); XCTAssertEqual(f.texts(f.worker).count, 1); XCTAssertTrue(f.texts(f.worker)[0].contains("Read the report"))
    }

    func testTheUsersMessageWakesItBeforeItIsRecorded() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.launchDelay = 100_000_000
        let receipts = c.state.receipts.count
        let sent = Task { try await c.send(f.lead, text: "Hello there") }
        await f.until("waking") { c.wakingSessionIDs.contains(f.lead) }
        XCTAssertEqual(c.state.receipts.count, receipts)
        try await sent.value
        XCTAssertEqual(f.texts(f.lead), ["Hello there"]); XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
        // Steering one that isn't running is the same.
        await f.until("idle") { f.session(f.lead).activeTurn == nil }
        f.age([f.lead]); c.state.supervisorUpdates = []; c.state.goals![0].reviewState = "none"
        await f.until("settled") { self.kinds(f, f.lead).isEmpty }
        await f.hibernate(f.lead)
        try await c.steer(f.lead, text: "One more")
        XCTAssertEqual(f.texts(f.lead), ["Hello there", "One more"])
    }

    func testAWorkersEndWakesItsLead() async throws {
        let f = try fixture(), c = f.c; try await f.settle(); await f.hibernate(f.lead); f.launches = []
        try await c.send(f.worker, text: "Go on")
        await f.ticking("the lead hears of it") { f.texts(f.lead).count == 1  }
        await f.until("settled") { f.session(f.lead).activeTurn == nil }
        for _ in 0..<3 { await f.tick() }
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertEqual(f.texts(f.lead).count, 1)
    }

    func testTheEndOfASnoozeWakesTheLead() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        try c.setGoalStatus(f.goal, status: "snoozed", until: Date().addingTimeInterval(3600))
        c.state.goals![0].reviewState = "none"; c.state.supervisorUpdates = []
        await f.until("its work is done") { c.goalWorkTasks.isEmpty }
        await f.hibernate(f.lead); f.launches = []
        // While it sleeps, a message waits (as for any paused goal).
        _ = try c.sendMessage(from: f.worker, to: f.lead, text: "Later")
        await f.tick(); XCTAssertEqual(f.launches, [])
        await f.tick(now: Date().addingTimeInterval(3700))
        await f.until("awake") { f.launches == [f.lead] && !f.session(f.lead).isHibernated }
        await f.ticking("told") { !f.texts(f.lead).isEmpty }
    }

    func testChangingTheModelOnlyWakesItForAnotherProvider() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        let other = ModelChoice(provider: .claude, model: "m", effort: "high")
        c.state.settings.modelCatalog = [ModelCapability(provider: .claude, model: "m", name: "M", efforts: ["low", "high"], defaultEffort: "low", isDefault: true)]
        try await c.changeModel(f.worker, to: other)
        XCTAssertEqual(f.session(f.worker).modelChoice, other); XCTAssertTrue(f.session(f.worker).isHibernated); XCTAssertEqual(f.launches, [])
        // Resuming starts it with that.
        try await c.wake(f.worker); XCTAssertEqual(f.launches, [f.worker])
        c.claudePlugins[f.worker] = c.directory.appendingPathComponent("x")
        XCTAssertTrue(try c.claudeArguments(f.session(f.worker)).contains("high"))
    }

    func testResumeIsTheUsersAndNothingElseStartsIt() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        // Refreshing its status, the 30 s reconciliation, restoring and showing it don't.
        _ = try await c.refresh(f.lead)
        c.maintenanceEnabled = true; c.lastReconciliation = .distantPast
        for _ in 0..<3 { await f.tick() }
        XCTAssertEqual(f.launches, [])
        try await c.wake(f.lead)
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertFalse(f.session(f.lead).isHibernated); XCTAssertEqual(f.texts(f.lead), [], "and it isn't asked anything")
        // Looked at and left without a turn, it can go down again.
        f.age([f.lead])
        await f.until("settled") { self.kinds(f, f.lead).isEmpty }
        await f.hibernate(f.lead)
        // Any other start of its process counts as a resume too.
        try await c.terminals!.launch(f.session(f.lead), plan: { try await c.terminalCLILaunchPlan(f.lead) })
        await f.until("connected") { !f.session(f.lead).isHibernated }
    }

    func testAFreshLeadReplacesAHibernatedOneWithoutStartingIt() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.state.sessions[f.index(f.lead)].context = ContextUsage(threadID: "lead-thread", tokens: 900_000)
        XCTAssertEqual(c.startFreshLeadsWhenIdle(now: Date().addingTimeInterval(60)), [f.goal])
        await c.goalWorkTasks[f.goal]?.value
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, f.lead); XCTAssertTrue(f.session(f.lead).archived); XCTAssertNil(f.session(f.lead).hibernatedAt)
        XCTAssertFalse(f.launches.contains(f.lead)); XCTAssertTrue(f.session(f.worker).isHibernated); XCTAssertEqual(f.session(f.worker).parentID, owner.id)
    }

    // MARK: Waking

    func testTwoThatWantItShareOneStart() async throws {
        let f = try fixture(), c = f.c; try await down(f); f.launchDelay = 50_000_000
        async let a: () = c.wake(f.lead), b: () = c.wake(f.lead, for: .work)
        c.requestWake(f.lead, for: .pending); _ = c.readyForDelivery(f.lead)
        _ = try await (a, b)
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertTrue(c.wakingSessionIDs.isEmpty); XCTAssertTrue(c.hibernation.wakes.isEmpty); XCTAssertEqual(c.hibernation.wakesRunning, 0)
    }

    func testOnlyAFewStartAtOnceAndTheUsersFirst() async throws {
        let f = try fixture(), c = f.c; try await f.settle()
        var ids: [String] = []
        for n in 0..<10 {
            var s = f.session(f.worker); s.id = UUID().uuidString; s.threadID = "thread-\(n)"; s.title = "Worker \(n)"; s.hibernatedAt = Date()
            c.state.sessions.append(s); ids.append(s.id)
            try Data("{}\n".utf8).write(to: f.transcript(s.id))
        }
        f.launchDelay = 150_000_000; f.launches = []
        for id in ids.dropLast() { c.requestWake(id, for: .pending) }
        await f.until("some started") { f.launches.count == Coordinator.wakeConcurrency }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(f.launches.count, Coordinator.wakeConcurrency)
        // The user's doesn't wait, nor does one that was waiting once the user wants it.
        let waiting = ids.dropLast().last!
        XCTAssertFalse(f.launches.contains(waiting))
        async let mine: () = c.wake(ids.last!), also: () = c.wake(waiting)
        await f.until("the user's started") { f.launches.contains(ids.last!) && f.launches.contains(waiting) }
        XCTAssertEqual(f.launches.count, Coordinator.wakeConcurrency + 2)
        _ = try await (mine, also)
        await f.until("all awake") { ids.allSatisfy { !f.session($0).isHibernated } }
        await f.until("all over") { c.hibernation.wakes.isEmpty }
        XCTAssertEqual(Set(f.launches).count, f.launches.count); XCTAssertEqual(c.hibernation.wakesRunning, 0); XCTAssertTrue(c.hibernation.wakeQueue.isEmpty)
    }

    func testAFailedStartKeepsTheWorkPendingSaysWhyAndIsTriedLessAndLess() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.failLaunch = { _ in YmuxError.message("No space left on device") }
        try c.postGoalLedgerReply(f.goal, text: "Anything new?")
        await f.until("failed") { c.hibernation.failures[f.lead] != nil && c.hibernation.wakes.isEmpty }
        let started = f.launches.count
        for _ in 0..<10 { await f.tick() }
        await f.until("quiet") { c.hibernation.wakes.isEmpty }
        XCTAssertEqual(f.launches.count, started, "not at every tick")
        XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertEqual(c.state.supervisorUpdates?.map(\.delivery), ["pending"])
        XCTAssertEqual(f.session(f.lead).activity, "Idle"); XCTAssertTrue(f.session(f.lead).isHibernated)
        XCTAssertEqual(c.attentionNote(c.state.goals![0])?.contains("No space left"), true)
        XCTAssertEqual(c.view.backgroundProblems(c.state.goals![0]).map(\.kind), [BackgroundProblem.ownerSetup])
        XCTAssertTrue(c.idleMailHold(f.lead)?.contains("couldn't resume") == true)
        XCTAssertEqual((1...7).map { Coordinator.wakeDelay(attempts: $0) }, [60, 120, 300, 900, 1800, 1800, 1800])
        XCTAssertEqual(f.log.components(separatedBy: "couldn't be resumed").count, 2)
        // Resume doesn't wait, and success clears the problem.
        f.failLaunch = nil
        try await c.wake(f.lead)
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        XCTAssertNil(c.claudeStartProblems[f.lead]); XCTAssertTrue(c.hibernation.failures.isEmpty)
        for _ in 0..<3 { await f.tick() }; XCTAssertEqual(f.texts(f.lead).filter { $0.contains("Anything new?") }.count, 1)
    }

    func testADialogInItsTerminalLeavesTheWorkPendingUntilItConnects() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.neverConnects = true
        let waited = Task { try await c.ensureTerminalCLI(f.lead, timeout: 0.2) }
        do { try await waited.value; XCTFail("connected") } catch { XCTAssertTrue(error is ClaudeNotConnected) }
        XCTAssertTrue(f.session(f.lead).isHibernated, "not connected yet"); XCTAssertEqual(f.session(f.lead).activity, "Idle")
        try c.postGoalLedgerReply(f.goal, text: "Hello?")
        await f.tick(); XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        f.neverConnects = false
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
        XCTAssertNil(f.session(f.lead).hibernatedAt)
    }

    func testAProcessThatEndsAtItsStartLeavesItHibernated() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.exitsAtStart = true
        do { try await c.wake(f.lead); XCTFail("awake") } catch { XCTAssertTrue(error.localizedDescription.contains("No conversation found"), error.localizedDescription) }
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertEqual(f.session(f.lead).activity, "Idle", "or it would be started again every 30 s")
        XCTAssertTrue(c.claudeStartProblems[f.lead]?.contains("No conversation found") == true)
        XCTAssertFalse(c.view.waitsForFinishedGoal(f.session(f.lead)))
    }

    func testAConversationThatIsGoneIsntStartedAndOffersANewLead() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.claudeStartProblems[f.lead] = "An earlier problem"
        try FileManager.default.removeItem(at: f.transcript(f.lead))
        try c.postGoalLedgerReply(f.goal, text: "Anything?")
        await f.until("failed") { c.hibernation.failures[f.lead] != nil }
        XCTAssertEqual(f.launches, []); XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertTrue(c.attentionNote(c.state.goals![0])?.contains("Start New Lead") == true); XCTAssertEqual(c.view.lostConversationIDs, [f.lead])
        // That takes the pending message along.
        try c.startNewLead(insteadOf: f.lead)
        XCTAssertTrue(c.lostConversationIDs.isEmpty)
        await f.ticking("a new lead") { c.goalOwner(c.state.goals![0]).map { $0.id != f.lead } == true }
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        await f.ticking("told") { !f.texts(owner.id).isEmpty  }
        XCTAssertTrue(f.session(f.lead).archived); XCTAssertNil(c.attentionNote(c.state.goals![0]))
    }

    func testAMissingCLIKeepsWorkPending() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.state.settings.claudeExecutable = "/nonexistent/claude"
        try c.postGoalLedgerReply(f.goal, text: "Anything?")
        for _ in 0..<3 { await f.tick() }
        XCTAssertEqual(f.launches, []); XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertTrue(f.session(f.lead).isHibernated)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
    }

    func testAMessageThatComesWhileItIsAskedIsntLeftInDoubt() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.worker])
        var result: Object = [:]
        f.onQuiesce = { _ in Task { @MainActor in result = (try? await c.deliverMessage(from: f.lead, to: f.worker, text: "Look now")) ?? [:] } }
        c.hibernation.nextScan = .distantPast; c.hibernationTick()
        await f.until("answered") { !result.isEmpty && c.hibernation.stopping.isEmpty }
        XCTAssertEqual(result["status"] as? String, "started_turn", "\(result)")
        await f.until("delivered") { f.texts(f.worker).count == 1 }
        XCTAssertEqual(c.state.supervisorUpdates?.first { $0.kind == "Message" }?.delivery, "delivered"); XCTAssertFalse(f.session(f.worker).isHibernated)
    }

    func testWorkThatComesWhileItIsStoppingIsDeliveredOnce() async throws {
        for wait in [0, 5, 20, 60, 120] as [UInt64] {
            let f = try fixture(), c = f.c; try await f.settle([f.lead])
            c.hibernation.nextScan = .distantPast; c.hibernationTick()
            try await Task.sleep(nanoseconds: wait * 1_000_000)
            try await c.send(f.lead, text: "Now")
            await f.until("settled") { c.hibernation.stopping.isEmpty && f.session(f.lead).activeTurn == nil }
            XCTAssertEqual(f.texts(f.lead), ["Now"], "\(wait) ms"); XCTAssertEqual(f.mostAtOnce, 1); XCTAssertFalse(f.session(f.lead).isHibernated)
        }
    }

    // MARK: Restarting ymux

    // MARK: With #391

    func testRestartLeadOnAHibernatedLeadWakesIt() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        f.stops = []
        try await c.restartGoalLead(f.goal)
        XCTAssertEqual(f.launches, [f.lead]); XCTAssertEqual(f.stops, [], "no process to stop"); XCTAssertEqual(f.hangUps.filter { $0 == f.lead }.count, 1, "only the hibernation's")
        XCTAssertFalse(f.session(f.lead).isHibernated); XCTAssertTrue(f.connected.contains(f.lead)); XCTAssertTrue(c.restartingAgents.isEmpty)
        XCTAssertTrue(f.session(f.worker).isHibernated)
        // An ordinary one is stopped and started, as before.
        f.launches = []
        try await c.restartGoalLead(f.goal)
        XCTAssertEqual(f.stops, [f.lead]); XCTAssertEqual(f.launches, [f.lead])
    }

    func testRestartLeadWhileItsBeingHibernated() async throws {
        let f = try fixture(), c = f.c; try await f.settle([f.lead])
        var restarted: Task<Void, Error>?
        f.launches = []
        f.onQuiesce = { _ in restarted = Task { @MainActor in try await c.restartGoalLead(f.goal) } }
        c.hibernation.nextScan = .distantPast; c.state.sessions[f.index(f.worker)].archived = true; c.hibernationTick()
        await f.until("asked") { restarted != nil }
        try await restarted!.value
        // It was kept and restarted, or hibernated and woken: either way a new process, connected.
        XCTAssertFalse(f.session(f.lead).isHibernated); XCTAssertTrue(f.connected.contains(f.lead))
        XCTAssertEqual(f.launches.filter { $0 == f.lead }.count, 1); XCTAssertTrue(c.hibernation.stopping.isEmpty)
    }

    /// An update whose delivery was unknown when ymux last ran (data from before #406, or a crash)
    /// counts as not delivered: it wakes the lead like any other and goes out once, saying it may repeat.
    func testAnUpdateInDoubtWhenYmuxStoppedWakesItAndGoesOnce() async throws {
        let f = try fixture(); try await f.settle()
        f.c.inFlight.insert(f.lead)
        try f.c.postGoalLedgerReply(f.goal, text: "Did this arrive?")
        f.c.state.goals![0].reviewState = "unknown"
        for j in (f.c.state.goals![0].reviewEvents ?? []).indices where f.c.state.goals![0].reviewEvents![j].delivery == "pending" { f.c.state.goals![0].reviewEvents![j].delivery = "unknown" }
        for u in (f.c.state.supervisorUpdates ?? []).indices { f.c.state.supervisorUpdates![u].delivery = "unknown" }
        f.c.state.sessions[f.index(f.lead)].hibernatedAt = Date()
        try f.c.persist("test.unknown_update")
        f.delivered = []; f.launches = []
        try await f.restart()
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertEqual(f.c.state.goals![0].reviewState, "pending")
        await f.ticking("delivered") { f.texts(f.lead).count == 1 && f.c.state.goals![0].reviewState == "none" }
        for _ in 0..<5 { await f.tick() }
        XCTAssertEqual(f.texts(f.lead).count, 1); XCTAssertTrue(f.texts(f.lead)[0].contains("Did this arrive?"))
        XCTAssertTrue(f.texts(f.lead)[0].hasPrefix(Coordinator.resendNote), f.texts(f.lead)[0])
        XCTAssertEqual(f.launches, [f.lead])
    }

    func testARestartDoesntStartItAndLosesNothing() async throws {
        let f = try fixture(); try await down(f)
        let since = f.session(f.lead).hibernatedAt
        try await f.restart()
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertEqual(f.session(f.lead).activity, "Idle")
        XCTAssertEqual(f.session(f.lead).hibernatedAt!.timeIntervalSince(since!), 0, accuracy: 0.01)
        XCTAssertEqual(f.session(f.manager).activity, "Unknown")
        f.launches = []
        await f.c.startClaudeWithoutCodex()
        XCTAssertEqual(f.launches, [f.manager], "the others are restored")
        for _ in 0..<3 { await f.tick() }
        XCTAssertFalse(f.launches.contains(f.lead))
        // Turned off, it still wakes for work.
        f.c.state.settings.hibernateIdleAgents = false
        try f.c.postGoalLedgerReply(f.goal, text: "Anything?")
        await f.ticking("delivered") { f.texts(f.lead).count == 1 }
    }

    /// The real `connect` and maintenance tick, with Codex there.
    func testConnectingAndReconcilingLeaveItStopped() async throws {
        let f = try fixture(); try await down(f)
        let peer = try WebSocketFixture(threadLifecycle: true)
        let host = HostRecord(endpoint: peer.endpoint, pid: getpid(), executable: "/unused", version: "fixture", instanceID: "fixture-host")
        try JSONEncoder().encode(host).write(to: f.c.directory.appendingPathComponent("host.json"))
        try await f.restart()
        defer { withExtendedLifetime(peer) {} }
        f.launches = []
        try await f.c.connect()
        XCTAssertTrue(f.c.client.connected); XCTAssertEqual(f.launches, [f.manager])
        f.c.maintenanceEnabled = true
        for _ in 0..<3 { f.c.lastReconciliation = .distantPast; await f.c.maintenanceTick() }
        XCTAssertEqual(f.launches, [f.manager]); XCTAssertTrue(f.session(f.lead).isHibernated && f.session(f.worker).isHibernated)
        // The tick is also what wakes it.
        try f.c.postGoalLedgerReply(f.goal, text: "Anything?")
        await f.until("delivered") { f.texts(f.lead).count == 1 }
    }

    func testACrashWhileItIsWakingKeepsTheMessagePending() async throws {
        let f = try fixture(); try await down(f)
        f.launchDelay = 5_000_000_000
        try f.c.postGoalLedgerReply(f.goal, text: "Before the crash")
        _ = try f.c.sendMessage(from: f.worker, to: f.lead, text: "Also this")
        await f.until("waking") { f.c.wakingSessionIDs.contains(f.lead) }
        await f.tick()
        f.launchDelay = 0
        try await f.restart(); f.c.recoverUncertainDeliveries()
        XCTAssertTrue(f.session(f.lead).isHibernated)
        XCTAssertEqual(f.c.state.goals![0].reviewState, "pending", "not unknown"); XCTAssertEqual(f.c.state.supervisorUpdates?.map(\.delivery), ["pending", "pending"])
        await f.ticking("delivered") { f.texts(f.lead).joined().contains("Also this")  }
        for _ in 0..<5 { await f.tick(); await f.until("idle") { f.session(f.lead).activeTurn == nil } }
        for text in ["Before the crash", "Also this"] { XCTAssertEqual(f.texts(f.lead).joined(separator: "|").components(separatedBy: text).count, 2, "\(text): \(f.texts(f.lead))") }
    }

    func testACrashBetweenTheSaveAndTheStopIsAHibernatedAgent() async throws {
        let f = try fixture(); try await f.settle([f.lead])
        f.c.fakeTerminals.onHangUp = { _ in }
        try? await f.c.hibernateNow(f.lead)
        try await f.restart()
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertEqual(f.session(f.lead).activity, "Idle")
        try await f.c.wake(f.lead); XCTAssertFalse(f.session(f.lead).isHibernated)
    }

    func testQuittingWhileItIsAskedLeavesItAwake() async throws {
        let f = try fixture(); try await f.settle([f.lead])
        f.onQuiesce = { [weak f] _ in f?.c.stopMaintenance() }
        f.c.hibernation.nextScan = .distantPast; f.c.hibernationTick()
        await f.until("over") { f.c.hibernation.stopping.isEmpty }
        XCTAssertFalse(f.session(f.lead).isHibernated); XCTAssertEqual(f.hangUps, [])
    }

    // MARK: What else happens to it

    func testArchivingUnarchivingFinishingAndReopening() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        try c.archiveSettledSession(f.worker)
        XCTAssertNil(f.session(f.worker).hibernatedAt); XCTAssertEqual(f.session(f.worker).activity, "Idle", "reusable")
        try c.archive(f.worker); XCTAssertFalse(f.session(f.worker).isHibernated)
        try c.setGoalStatus(f.goal, status: "done")
        XCTAssertFalse(c.view.attachesTerminalWhenShown(f.session(f.lead)))
        XCTAssertEqual(f.launches, []); XCTAssertEqual(f.session(f.lead).activity, "Idle")
        try c.setGoalStatus(f.goal, status: "active")
        await f.ticking("reopening tells it") { f.texts(f.lead).count == 1  }
    }

    func testRetiringAHibernatedWorkerOfADoneGoal() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        try c.setGoalStatus(f.goal, status: "done")
        XCTAssertTrue(f.session(f.worker).archived); XCTAssertNil(f.session(f.worker).hibernatedAt); XCTAssertEqual(f.launches, [])
    }

    func testAGoalThatMovesTakesNoHibernationAlong() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.state.goals![0].move = GoalMoveMark(moveID: "m", stage: .leaving, peerName: "box", peerHostID: "h", since: Date())
        c.state.goalMoves = [GoalMove(id: "m", role: .source, rootGoalID: f.goal, goalIDs: [f.goal], sessionIDs: [f.lead, f.worker], peerHostID: "h", peerName: "box", stage: .stopping)]
        do { try await c.wake(f.lead); XCTFail("started during a move") } catch { XCTAssertTrue(error is GoalMoving, "\(error)") }
        XCTAssertTrue(f.session(f.lead).isHibernated); XCTAssertNil(c.hibernation.failures[f.lead], "it isn't a failure to start")
    }

    func testOlderAndNewerDataBothLoad() throws {
        var s = Session(projectID: "p", title: "t", workspace: "w"); s.modelChoice = ModelChoice(provider: .claude, model: "m", effort: "")
        var plain = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? Object)
        XCTAssertNil(plain["hibernatedAt"]); XCTAssertFalse(try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: plain)).isHibernated)
        s.hibernatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let data = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(Session.self, from: data).hibernatedAt, s.hibernatedAt)
        // An older ymux decodes what it knows and ignores the rest.
        struct Old: Codable { var id: String; var activity: String }
        XCTAssertEqual(try JSONDecoder().decode(Old.self, from: data).id, s.id)
        plain = [:]
        // It only means something on a live Claude session.
        for change in [{ $0.archived = true }, { $0.modelChoice = ModelChoice(provider: .codex, model: "m", effort: "") }, { $0.retiredAt = Date() }] as [(inout Session) -> Void] {
            var other = s; change(&other); XCTAssertFalse(other.isHibernated)
        }
        XCTAssertTrue(Settings().hibernatesIdleAgents)
        var settings = Settings(); settings.hibernateIdleAgents = false
        XCTAssertFalse(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)).hibernatesIdleAgents)
    }

    func testALongHibernatedConversationIsWrittenOnceAndNothingIsAsked() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        c.state.sessions[f.index(f.lead)].hibernatedAt = Date().addingTimeInterval(-15 * 86400)
        c.state.sessions[f.index(f.worker)].hibernatedAt = Date().addingTimeInterval(-16 * 86400)
        c.hibernation.nextScan = .distantPast; c.hibernationTick()
        await f.until("one") { !f.session(f.lead).isHibernated || !f.session(f.worker).isHibernated }
        XCTAssertEqual(f.launches.count, 1, "one at a time")
        await f.until("both") { c.hibernation.nextScan = .distantPast; c.hibernationTick(); return !f.session(f.lead).isHibernated && !f.session(f.worker).isHibernated }
        XCTAssertEqual(f.launches.count, 2)
        XCTAssertEqual(f.delivered.count, 0)
        // A finished goal's agents are left alone, as before.
        c.state.sessions[f.index(f.lead)].hibernatedAt = Date().addingTimeInterval(-15 * 86400); c.state.goals![0].status = "done"; f.launches = []
        c.hibernation.nextScan = .distantPast; c.hibernationTick(); try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(f.launches, [])
    }

    func testALostAgentsExitIsntAWake() async throws {
        let f = try fixture(), c = f.c; try await down(f)
        // Closing the terminal of one that has none, as Detach and quitting do.
        c.terminalEnded(f.lead, exit: nil)
        XCTAssertEqual(f.session(f.lead).activity, "Idle"); XCTAssertTrue(f.session(f.lead).isHibernated)
        // An ordinary one that ends is still reported.
        try await c.wake(f.lead); f.crash(f.lead)
        XCTAssertEqual(f.session(f.lead).activity, "Unknown")
    }

    func testTheLogIsPrivateAndBounded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-hibernation-log-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for n in 0..<6000 { HibernationLog.append("line \(n) " + String(repeating: "x", count: 60), to: url) }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertLessThan(attributes[.size] as! Int, HibernationLog.limit + 200); XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertTrue(lines.first!.hasPrefix("line ")); XCTAssertTrue(lines.last!.hasPrefix("line 5999 "))
    }
}
