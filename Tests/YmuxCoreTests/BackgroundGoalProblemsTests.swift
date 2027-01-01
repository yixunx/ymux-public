import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #295: a background goal leaves Background when it needs the user or has a problem, says
/// why, notifies once per problem, and goes back once it's resolved. Runs its lead closes
/// with nothing for the user stay out of Done.
final class BackgroundGoalProblemsTests: XCTestCase {
    /// Posts the app would notify of: agents' posts and ymux's problem entries, as the
    /// notifier filters them (`GoalNotification`).
    final class Heard { var entries: [GoalLedgerEntry] = [] }

    /// A top-level background goal with an automatic lead, idle with nothing left to do.
    @MainActor private func fixture(root: URL? = nil) throws -> (c: Coordinator, goal: String, lead: String, heard: Heard) {
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("ymux-background-problems-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true)
        lead.threadID = "lead-thread"; lead.lastOutcome = "completed"
        var goal = Goal(managerID: lead.id, title: "Backup check 2026-11-11")
        goal.automaticOwner = true; goal.projectIDs = [project.path]; goal.workState = "agent"; goal.background = true
        goal.completionEvidence = "Run in progress."
        goal.coordinatorGeneration = 1; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        c.state.sessions = [lead]; c.state.goals = [goal]
        try c.persist()
        let heard = Heard()
        _ = c.addAgentPostListener { [weak c] goal, entry in
            if GoalNotification(goal: goal, entry: entry, background: c?.goalRunsInBackground(goal) ?? true) != nil { heard.entries.append(entry) }
        }
        return (c, goal.id, lead.id, heard)
    }
    /// Reload the same SQLite rows without holding two coordinators' locks on one store.
    @MainActor private func reload(_ c: Coordinator) throws -> Coordinator {
        c.flushSaves()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-background-reload-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        let snapshot = try Store.readOnlySnapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        do {
            let store = try Store(url: path.appendingPathComponent("ymux.sqlite"))
            try store.save(snapshot)
        }
        let reopened = try Coordinator(directory: path)
        reopened.discoverProjects()
        return reopened
    }

    @MainActor private func hosts(_ c: Coordinator) -> [MergedSidebar.Host] {
        c.projection.applyIfStale()
        XCTAssertTrue(c.projection.matchesModel)
        return [MergedSidebar.Host(c.projection, id: nil)]
    }
    /// Where the sidebar lists the goal, checked against the host API's answer (the iPhone's).
    @MainActor private func inBackground(_ c: Coordinator, _ goal: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let sidebar = hosts(c), listed = c.projection.inBackground(goal)
        XCTAssertEqual(MergedSidebar.background(sidebar).map(\.id).contains(goal), listed, file: file, line: line)
        XCTAssertNotEqual(MergedSidebar.statusSections(sidebar).contains { $0.nodes.map(\.id).contains(goal) }, listed, "listed in exactly one place", file: file, line: line)
        XCTAssertEqual(HostService(model: c, hostName: "test", ymuxVersion: "9.9.9").summaries()[goal]?.inBackground, listed, file: file, line: line)
        return listed
    }
    @MainActor private func goal(_ c: Coordinator, _ id: String) -> Goal { c.state.goals!.first { $0.id == id }! }
    @MainActor private func session(_ c: Coordinator, _ id: String) -> Int { c.state.sessions.firstIndex { $0.id == id }! }
    @MainActor private func alerts(_ c: Coordinator, _ id: String) -> [GoalLedgerEntry] { (goal(c, id).ledgerEntries ?? []).filter(GoalNotification.isBackgroundAlert) }
    @MainActor private func reason(_ c: Coordinator, _ id: String) -> String? { hosts(c).first!.projection.goals[id]?.backgroundProblem }
    @MainActor private func fail(_ c: Coordinator, _ id: String, turn: String, message: String) {
        let i = session(c, id)
        c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle"
        c.state.sessions[i].lastOutcome = "failed: {\"message\":\"\(message)\"}"; c.state.sessions[i].reportedTurnID = turn; c.state.sessions[i].reportedTurnStatus = "failed"
    }


    @MainActor func testFailedCheckSurvivesProjectionOnRestartAndOnlyFormatsAFutureRetry() throws {
        let (c, id, lead, _) = try fixture()
        c.state.goals?[0].workState = "external"
        var check = GoalCheck(condition: "Backup", method: "Check", nextCheck: Date().addingTimeInterval(-60))
        check.pendingAsk = .started(reviewID: "ask", turnID: "turn")
        c.state.goals?[0].checks = [check]
        fail(c, lead, turn: "turn", message: "try later")
        c.recordGoalCheckTurn(sessionID: lead, turnID: "turn", status: "failed", outcome: "failed: try later")
        try c.ensureGoalLedger(id)
        try c.persist()
        let reopened = try reload(c)
        reopened.reconcileBackgroundGoalsWithProjection()
        let saved = goal(reopened, id)
        let next = try XCTUnwrap(saved.checks.first?.nextAskAt)
        XCTAssertTrue(reopened.projection.goals[id]?.attentionNote?.contains(GoalRepeat.format(next, .clock)) == true)
        XCTAssertTrue(reopened.view.checkRetryTime(saved, now: next.addingTimeInterval(3 * 86400)).contains("once"))
        var invalid = saved
        invalid.checks[0].lastAskFailureAt = Date(timeIntervalSince1970: 1e100)
        XCTAssertEqual(reopened.view.visibleCheckRetryFailure(invalid), "The lead agent's last turn failed: try later.")
    }

    @MainActor func testCheckFailureHidesDuringUnrelatedLeadWorkAndReturnsAfterInterruption() throws {
        let (c, g, lead, heard) = try fixture()
        c.state.goals?[0].workState = "external"
        var check = GoalCheck(condition: "Backup", method: "Check the result", nextCheck: Date().addingTimeInterval(-60))
        check.pendingAsk = .started(reviewID: "first-ask", turnID: "check-0326")
        c.state.goals?[0].checks = [check]
        fail(c, lead, turn: "check-0326", message: "check failed")
        c.recordGoalCheckTurn(sessionID: lead, turnID: "check-0326", status: "failed", outcome: "failed: check failed")
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))

        for turn in ["reply-1030", "update", "message", "claude-self-start", "unrelated-with-check-queued"] {
            if turn == "unrelated-with-check-queued" { c.state.goals?[0].checks[0].pendingAsk = .queued(reviewID: "queued") }
            c.observe("turn/started", ["threadId": "lead-thread", "turn": ["id": turn, "selfStarted": turn == "claude-self-start"]])
            c.reconcileBackgroundGoals()
            XCTAssertTrue(inBackground(c, g), turn)
            XCTAssertNil(reason(c, g), turn)
            XCTAssertNil(c.view.leadTurnFailure(goal(c, g)), turn)
            c.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": turn, "status": "interrupted"]])
            c.reconcileBackgroundGoals()
            XCTAssertFalse(inBackground(c, g))
            XCTAssertTrue(reason(c, g)?.contains("check failed") == true)
        }
        XCTAssertEqual(heard.entries.count, 1, "The same failure didn't occur again")
        c.observe("turn/started", ["threadId": "lead-thread", "turn": ["id": "reply-fails"]])
        c.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": "reply-fails", "status": "failed", "error": ["message": "reply failed"]]])
        c.reconcileBackgroundGoals()
        XCTAssertTrue(reason(c, g)?.contains("reply failed") == true)
    }

    @MainActor func testLaterCheckUpdateClearsFailureEvenWhenItsTurnEndIsLost() throws {
        let (c, g, lead, _) = try fixture()
        let now = Date()
        c.state.goals?[0].workState = "external"
        var check = GoalCheck(condition: "Backup", method: "Check the result", nextCheck: now.addingTimeInterval(-60))
        check.pendingAsk = .started(reviewID: "first-ask", turnID: "check-0326")
        c.state.goals?[0].checks = [check]
        fail(c, lead, turn: "check-0326", message: "check failed")
        c.recordGoalCheckTurn(sessionID: lead, turnID: "check-0326", status: "failed", outcome: "failed: check failed")
        c.reconcileBackgroundGoals()

        func update(_ args: Object) throws {
            let base: Object = ["goal_id": g, "expected_revision": goal(c, g).revision]
            _ = try c.updateGoal(managerID: lead, args: base.merging(args) { _, value in value }, now: now.addingTimeInterval(10))
        }
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "check-0928"
        c.state.goals?[0].checks[0].pendingAsk = .started(reviewID: "second-ask", turnID: "check-0928")
        var otherManager = Session(projectID: c.state.sessions[0].projectID, title: "Manager", workspace: c.state.sessions[0].workspace, manager: true)
        otherManager.threadID = "manager-thread"
        let worker = Session(projectID: otherManager.projectID, title: "Worker", workspace: otherManager.workspace)
        c.state.sessions.append(contentsOf: [otherManager, worker])
        for actor in [otherManager.id, worker.id, "human"] {
            XCTAssertThrowsError(try c.updateGoal(managerID: actor, args: ["goal_id": g,
                "expected_revision": goal(c, g).revision, "ledger_message": "All checked"]))
            XCTAssertNotNil(goal(c, g).checkRetryFailure)
        }
        try update(["add_artifacts": [["title": "Link", "url": "https://example.com"]]])
        XCTAssertNotNil(goal(c, g).checkRetryFailure)
        try update(["ledger_message": "Checking the backup"])
        XCTAssertNotNil(goal(c, g).checkRetryFailure, "The overdue check still needs a result or a new time")
        try update(["ledger_message": "Backup verified", "external_checks": [
            ["id": check.id, "condition": "Backup", "check_method": "Check the result", "next_check_at": ISO8601DateFormatter().string(from: now.addingTimeInterval(86400))],
        ]])
        XCTAssertNil(goal(c, g).checkRetryFailure, "A successful update after the failure is enough")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
        c.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": "check-0928", "status": "interrupted"]])
        XCTAssertNil(goal(c, g).checkRetryFailure, "A lost turn end does not restore an earlier failure")
    }

    @MainActor func testCheckDispatchOriginAndFailureIdentitySurviveRestartAndRemoteMapping() throws {
        let (c, g, lead, _) = try fixture()
        let now = Date()
        c.state.goals?[0].workState = "external"
        var check = GoalCheck(condition: "Backup", method: "Check it", nextCheck: now.addingTimeInterval(-60))
        check.pendingAsk = .started(reviewID: "first", turnID: "failed-check")
        c.state.goals?[0].checks = [check]
        fail(c, lead, turn: "failed-check", message: "same error")
        c.recordGoalCheckTurn(sessionID: lead, turnID: "failed-check", status: "failed", outcome: c.state.sessions[0].lastOutcome)
        c.reconcileBackgroundGoals()
        let key = try XCTUnwrap(goal(c, g).backgroundProblems?.first?.key)

        let review = try XCTUnwrap(c.queueGoalReview(g, reason: "Retry backup", tracked: true))
        c.state.goals?[0].checks[0].pendingAsk = .queued(reviewID: review)
        let request = goal(c, g)
        c.state.goals?[0].reviewState = "sending"
        c.state.goals?[0].reviewEvents?[0].delivery = "sending"

        func remoteView(of model: Coordinator) throws -> WorkspaceView {
            let host = HostWorkspaceFeed(model: model).workspace()
            let wire = try HostJSON.decoder().decode(HostAPI.Workspace.self, from: HostJSON.encoder().encode(host))
            return HostWorkspaceMapping.view(wire, discussions: [:], settings: Settings(), connected: true, offline: nil)
        }
        func assertRemoteNote(_ model: Coordinator, visible: Bool, line: UInt = #line) throws {
            let remote = try remoteView(of: model)
            let projection = try XCTUnwrap(remote.state.goals?.first, line: line)
            XCTAssertEqual(remote.leadTurnFailure(projection) != nil, visible, line: line)
            XCTAssertEqual(projection.backgroundProblems?.first?.key, visible ? key : nil, line: line)
        }

        c.observe("turn/started", ["threadId": "lead-thread", "turn": ["id": "claude-self", "selfStarted": true]])
        c.bindGoalCheckAsks([request], sessionID: lead, turnID: "claude-self")
        XCTAssertEqual(goal(c, g).checks[0].pendingAsk, .queued(reviewID: review))
        c.reconcileBackgroundGoals()
        try assertRemoteNote(c, visible: false)

        c.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": "claude-self", "status": "interrupted"]])
        c.observe("turn/started", ["threadId": "lead-thread", "turn": ["id": "retry"]])
        c.reconcileBackgroundGoals()
        try assertRemoteNote(c, visible: false) // the lead runs a turn again: the warning is gone (#412)
        try c.persist()
        let pending = try reload(c)
        pending.reconcileBackgroundGoals()
        // What was being sent when ymux stopped counts as not delivered (#406): the check goes out again.
        XCTAssertEqual(goal(pending, g).reviewState, "pending")
        XCTAssertNil(goal(pending, g).backgroundProblems?.first?.key)
        XCTAssertNil(pending.view.leadTurnFailure(goal(pending, g)))

        c.bindGoalCheckAsks([request], sessionID: lead, turnID: "retry")
        c.state.goals?[0].reviewState = "none"; c.state.goals?[0].reviewEvents = nil
        try c.persist()
        let accepted = try reload(c)
        accepted.reconcileBackgroundGoals()
        XCTAssertNil(goal(accepted, g).backgroundProblems?.first?.key, "the retry is running")
        try assertRemoteNote(accepted, visible: false)
        // It failed: its failure is the warning, in the remote view too.
        accepted.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": "retry", "status": "failed", "error": ["message": "same error"]]])
        accepted.reconcileBackgroundGoals()
        let retryKey = try XCTUnwrap(goal(accepted, g).checkRetryFailureKey)
        XCTAssertNotEqual(retryKey, key)
        XCTAssertEqual(goal(accepted, g).backgroundProblems?.first?.key, retryKey)
        let remote = try remoteView(of: accepted)
        XCTAssertNotNil(remote.leadTurnFailure(try XCTUnwrap(remote.state.goals?.first)))
    }

    @MainActor func testFailureAfterTheCheckAlreadyUpdatedItsPlanIsANewFailure() throws {
        let (c, g, lead, _) = try fixture()
        let now = Date()
        c.state.goals?[0].workState = "external"
        var check = GoalCheck(condition: "Backup", method: "Check it", nextCheck: now.addingTimeInterval(-60))
        check.pendingAsk = .started(reviewID: "first", turnID: "failed-check")
        c.state.goals?[0].checks = [check]
        fail(c, lead, turn: "failed-check", message: "same error")
        c.recordGoalCheckTurn(sessionID: lead, turnID: "failed-check", status: "failed", outcome: c.state.sessions[0].lastOutcome)
        c.reconcileBackgroundGoals()
        let oldKey = try XCTUnwrap(goal(c, g).checkRetryFailureKey)
        let review = try XCTUnwrap(c.queueGoalReview(g, reason: "Retry backup", tracked: true))
        c.state.goals?[0].checks[0].pendingAsk = .queued(reviewID: review)
        let request = goal(c, g)
        c.observe("turn/started", ["threadId": "lead-thread", "turn": ["id": "retry"]])
        c.bindGoalCheckAsks([request], sessionID: lead, turnID: "retry")
        let checks: [Object] = [["id": check.id, "condition": check.condition, "check_method": check.method,
                                 "next_check_at": ISO8601DateFormatter().string(from: now.addingTimeInterval(86400))]]
        _ = try c.updateGoal(managerID: lead, args: ["goal_id": g, "expected_revision": goal(c, g).revision, "external_checks": checks], now: now.addingTimeInterval(-10))
        XCTAssertEqual(goal(c, g).checkRetryFailureKey, oldKey, "A stale timestamp cannot predate the failure")
        _ = try c.updateGoal(managerID: lead, args: ["goal_id": g, "expected_revision": goal(c, g).revision,
                                                    "add_artifacts": [["title": "Report", "url": "https://example.com"]]], now: now.addingTimeInterval(5))
        XCTAssertEqual(goal(c, g).checkRetryFailureKey, oldKey, "Artifacts alone do not settle a failed check, even if all checks are now in the future")
        _ = try c.updateGoal(managerID: lead, args: ["goal_id": g, "expected_revision": goal(c, g).revision, "ledger_message": "Checked and rescheduled."], now: now.addingTimeInterval(10))
        XCTAssertNil(goal(c, g).checkRetryFailure)
        c.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": "retry", "status": "failed", "error": ["message": "same error"]]])
        c.reconcileBackgroundGoals()
        XCTAssertNotNil(goal(c, g).checkRetryFailureKey)
        XCTAssertNotEqual(goal(c, g).checkRetryFailureKey, oldKey)
        XCTAssertEqual(goal(c, g).backgroundProblems?.first?.key, goal(c, g).checkRetryFailureKey)
    }

    @MainActor func testLegacyCheckDismissalPersistsAndNewIdenticalFailureIsDistinct() throws {
        let (original, g, lead, _) = try fixture()
        original.state.goals?[0].workState = "external"
        fail(original, lead, turn: "legacy-id", message: "same error")
        original.state.goals?[0].checkRetryFailure = original.state.sessions[0].lastOutcome
        original.reconcileBackgroundGoals()
        original.flushSaves()

        let c = try reload(original)
        let legacy = "check-retry:" + g
        c.reconcileBackgroundGoals()
        XCTAssertEqual(goal(c, g).backgroundProblems?.first?.key, legacy)
        XCTAssertTrue(try c.dismissBackgroundProblem(g, key: legacy))
        XCTAssertFalse(try c.dismissBackgroundProblem(g, key: legacy))
        XCTAssertTrue(inBackground(c, g))
        XCTAssertNil(c.view.leadTurnFailure(goal(c, g)))
        var due = GoalCheck(condition: "Backup", method: "Check it", nextCheck: Date().addingTimeInterval(-60))
        due.requestedAt = Date().addingTimeInterval(-300)
        due.askCount = GoalCheck.askLimit
        c.state.sessions[0].activity = "Idle"
        c.state.goals?[0].checks = [due]
        XCTAssertEqual(c.view.goalAttentionKind(goal(c, g)), .checkNeedsUpdate)
        XCTAssertTrue(c.view.attentionNote(goal(c, g))?.contains("overdue") == true)
        try c.persist()
        c.flushSaves()

        let reopened = try reload(c)
        reopened.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(reopened, g))
        XCTAssertEqual(goal(reopened, g).dismissedBackgroundProblemKeys, [legacy])
        var check = GoalCheck(condition: "Backup", method: "Check it", nextCheck: Date().addingTimeInterval(-1))
        check.pendingAsk = .started(reviewID: "retry", turnID: "new-id")
        reopened.state.goals?[0].checks = [check]
        fail(reopened, lead, turn: "new-id", message: "same error")
        reopened.recordGoalCheckTurn(sessionID: lead, turnID: "new-id", status: "failed", outcome: reopened.state.sessions[0].lastOutcome)
        reopened.reconcileBackgroundGoals()
        XCTAssertNil(goal(reopened, g).dismissedBackgroundProblemKeys, "New occurrence retires the old dismissal")
        XCTAssertNotEqual(goal(reopened, g).backgroundProblems?.first?.key, legacy)
        XCTAssertFalse(try reopened.dismissBackgroundProblem(g, key: legacy), "An old client command cannot hide the new failure")
        XCTAssertFalse(inBackground(reopened, g))
        XCTAssertEqual(alerts(reopened, g).count, 2)
    }

    @MainActor func testDismissedStopAdvancesInbox() throws {
        let (c, g, lead, heard) = try fixture()
        fail(c, lead, turn: "failed", message: "disk full")
        c.reconcileBackgroundGoals(now: Date(timeIntervalSince1970: 10))
        let stop = try XCTUnwrap(goal(c, g).backgroundProblems?.first)
        let inbox = InboxSession(host: .init(items: { c.view.inboxItems() }, isOpen: { _, _ in false },
            outcome: { c.view.inboxOutcome($0, baseline: $1) }, humanEntry: { _ in nil },
            userEnded: { c.view.inboxUserEnded($0, baseline: $1) }, held: { _, _ in nil }, reviewMark: { _, _ in nil },
            edited: { _ in nil }, complete: { _ in }, isSending: { _, _ in false }, isAvailable: { c.view.inboxItemIsHere($0) },
            schedule: { _, _ in {} }))
        XCTAssertEqual(inbox.current?.kind, .problem(goalID: g, key: stop.key))

        XCTAssertTrue(try c.dismissBackgroundProblem(g, key: stop.key))
        XCTAssertNil(c.view.leadTurnFailure(goal(c, g)))
        XCTAssertNil(c.view.attentionNoteProblemKind(goal(c, g)))
        inbox.refresh()
        XCTAssertEqual(inbox.currentOutcome, .dismissed)
        XCTAssertTrue(inbox.currentIsFinished, "The #380 controller goes on when the user finished this item")
        XCTAssertEqual(heard.entries.count, 1, "Dismiss does not add a notification")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
        XCTAssertEqual(c.view.attentionNote(goal(c, g)), "No agent is working on this goal. Ask for an update to continue.")
        c.observe("turn/started", ["threadId": "lead-thread", "turn": ["id": "later"]])
        c.reconcileBackgroundGoals()
        XCTAssertEqual(goal(c, g).dismissedBackgroundProblemKeys, [stop.key], "An active turn does not erase the old dismissal yet")
        c.observe("turn/completed", ["threadId": "lead-thread", "turn": ["id": "later", "status": "interrupted"]])
        c.reconcileBackgroundGoals()
        let interrupted = try XCTUnwrap(goal(c, g).backgroundProblems?.first)
        XCTAssertTrue(interrupted.canDismiss)
        XCTAssertNotEqual(interrupted.key, stop.key)
        XCTAssertNil(goal(c, g).dismissedBackgroundProblemKeys)
        XCTAssertTrue(try c.dismissBackgroundProblem(g, key: interrupted.key))
        XCTAssertTrue(inBackground(c, g))
        XCTAssertNotNil(c.view.attentionNote(goal(c, g)))
    }

    @MainActor func testDismissalLeavesASeparateHumanActionInNeedsYou() throws {
        let (c, g, lead, _) = try fixture()
        c.state.goals?[0].humanActions = ["Review the backup policy"]
        fail(c, lead, turn: "failed", message: "disk full")
        c.reconcileBackgroundGoals()
        let key = try XCTUnwrap(goal(c, g).backgroundProblems?.first?.key)
        XCTAssertTrue(try c.dismissBackgroundProblem(g, key: key))
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(c.view.inboxItems().map(\.kind), [.action(goalID: g, action: "Review the backup policy")])
        XCTAssertFalse(goal(c, g).ledgerEntries?.last?.body.hasPrefix("Back in Background") == true,
                       "Last entry: \(goal(c, g).ledgerEntries?.last?.body ?? "(none)")")
    }

    @MainActor func testPiLengthStopFailsAndSurfacesBackgroundGoal() async throws {
        let (c, g, lead, heard) = try fixture()
        c.state.sessions[0].modelChoice = ModelChoice(provider: .pi, model: "fixture/length", effort: "off")
        c.claudePlugins[lead] = c.directory.appendingPathComponent("pi-binding")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))

        c.queueGoalReview(g, reason: "New user work")
        c.state.goals?[0].reviewState = "none"
        c.state.goals?[0].reviewEvents?[0].delivery = "delivered"
        c.state.goals?[0].reviewEvents?[0].turnID = "limited"
        let event: Object = ["binding": "pi-binding", "threadId": "lead-thread", "turnId": "limited"]
        _ = try await c.terminalCLIRequest(lead, operation: "event", body: event.merging(["kind": "started"]) { _, value in value })
        _ = try await c.terminalCLIRequest(lead, operation: "event", body: event.merging(["kind": "completed", "reason": "length", "answer": ""]) { _, value in value })

        let ended = c.state.sessions[0]
        XCTAssertEqual(ended.reportedTurnStatus, "failed")
        XCTAssertTrue(ended.lastOutcome.hasPrefix("failed"))
        XCTAssertTrue(ended.latestOutput.contains("output token limit (maxTokens)"))
        XCTAssertTrue(ended.latestOutput.contains("Reply in this discussion to continue"))
        XCTAssertTrue(c.leadTurnFailure(goal(c, g))?.contains("output token limit") == true)
        XCTAssertEqual(goal(c, g).coordinatorResult, ended.latestOutput)
        XCTAssertEqual(goal(c, g).reviewEvents?.first?.delivery, "consumed")
        XCTAssertTrue(goal(c, g).repairRequested)
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
        XCTAssertTrue(reason(c, g)?.contains("output token limit") == true)
        XCTAssertEqual(heard.entries.count, 1)
    }

    /// The lead's turn failed and nothing else runs: the goal leaves Background with the
    /// reason, notifies once however often ymux looks, and goes back when the lead runs again.
    /// Another failed turn is a new problem and notifies again.
    @MainActor func testALeadsFailedTurnSurfacesWithItsReasonNotifiesOnceAndGoesBack() throws {
        let (c, g, lead, heard) = try fixture()
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g)); XCTAssertNil(goal(c, g).backgroundProblems)

        fail(c, lead, turn: "turn-1", message: "rate limit reached")
        XCTAssertTrue(c.reconcileBackgroundGoals())
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
        XCTAssertEqual(reason(c, g), "The lead agent's last turn failed: rate limit reached, and no agent is working on the goal.")
        XCTAssertEqual(HostService(model: c, hostName: "t", ymuxVersion: "9").summaries()[g]?.backgroundProblem, reason(c, g))
        // The goal page says it once: the failed-turn note is the same problem.
        XCTAssertNotNil(c.attentionNote(goal(c, g)))
        XCTAssertEqual(c.view.attentionNoteProblemKind(goal(c, g)), BackgroundProblem.agentStopped)
        XCTAssertEqual(HostService(model: c, hostName: "t", ymuxVersion: "9").summaries()[g]?.attentionNoteInProblem, true)
        XCTAssertEqual(alerts(c, g).count, 1)
        XCTAssertEqual(alerts(c, g).first?.body, "Out of Background: " + reason(c, g)!)
        XCTAssertEqual(heard.entries.map(\.id), alerts(c, g).map(\.id), "one notification")
        XCTAssertEqual(GoalNotification(goal: goal(c, g), entry: heard.entries[0], background: true)?.body, alerts(c, g)[0].body)
        XCTAssertNotNil(goal(c, g).unseenUpdateAt, "marked unread")
        XCTAssertTrue(hosts(c).first!.projection.goals[g]!.showsUnreadDot, "out of Background, the unread dot shows")
        XCTAssertTrue(hosts(c).first!.projection.goals[g]!.showsBackgroundMark)
        XCTAssertEqual(goal(c, g).surfacedFromBackground, true)

        // Looking again changes nothing and notifies no more.
        XCTAssertFalse(c.reconcileBackgroundGoals()); c.reconcileBackgroundGoals()
        XCTAssertEqual(alerts(c, g).count, 1); XCTAssertEqual(heard.entries.count, 1)

        // The user replies; the lead's new turn runs: busy, so nothing's wrong now, and it's back.
        let i = session(c, lead)
        c.state.sessions[i].activeTurn = "turn-2"; c.state.sessions[i].activity = "Running"
        XCTAssertTrue(c.reconcileBackgroundGoals())
        XCTAssertTrue(inBackground(c, g)); XCTAssertNil(goal(c, g).backgroundProblems)
        XCTAssertEqual(goal(c, g).ledgerEntries?.last?.body, "Back in Background: the problem that brought the goal out is resolved.")
        XCTAssertFalse(hosts(c).first!.projection.goals[g]!.showsUnreadDot, "back in Background: no unread dot")
        c.state.sessions[i].activeTurn = nil; c.state.sessions[i].lastOutcome = "completed"; c.state.sessions[i].reportedTurnID = "turn-2"; c.state.sessions[i].reportedTurnStatus = "completed"
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))

        // A later turn fails too: a new problem, one more notification.
        fail(c, lead, turn: "turn-3", message: "rate limit reached")
        c.reconcileBackgroundGoals(); c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(alerts(c, g).count, 2); XCTAssertEqual(heard.entries.count, 2)
    }

    /// #485: a change queues a reconcile, which reads the sidebar's projection. While the user
    /// types, the projection waits for a pause, and the reconcile waits with it instead of
    /// rebuilding it after every change; then it runs and finds the same problem.
    @MainActor func testWhileTypingTheReconcileWaitsForTheProjectionsRebuild() async throws {
        let (c, g, lead, heard) = try fixture()
        c.reconcileBackgroundGoals(); c.projection.applyIfStale()
        try await Task.sleep(nanoseconds: 50_000_000)
        let rebuilds = c.projection.rebuilds
        c.viewRefresh.keyPressed()
        fail(c, lead, turn: "turn-1", message: "rate limit reached")
        for _ in 0..<4 { c.viewRefresh.keyPressed(); try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(c.projection.rebuilds, rebuilds, "no rebuild while typing")
        XCTAssertNil(goal(c, g).backgroundProblems, "the reconcile waits for the rebuild")
        XCTAssertTrue(c.backgroundReconcileWaits)
        // A pause in typing: the projection rebuilds, and the reconcile runs right after.
        for _ in 0..<100 where goal(c, g).backgroundProblems == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
        XCTAssertGreaterThan(c.projection.rebuilds, rebuilds)
        XCTAssertEqual(alerts(c, g).count, 1); XCTAssertEqual(heard.entries.count, 1)
        XCTAssertFalse(c.backgroundReconcileWaits)
        XCTAssertFalse(inBackground(c, g))
    }

    /// Typing without a pause holds the projection, and so the reconcile, for at most `maxDelay`.
    @MainActor func testTypingWithoutAPauseHoldsTheReconcileOnlyAsLongAsTheProjection() async throws {
        let (c, g, lead, _) = try fixture()
        c.reconcileBackgroundGoals(); c.projection.applyIfStale()
        c.viewRefresh.maxDelay = 0.3
        c.viewRefresh.keyPressed()
        fail(c, lead, turn: "turn-1", message: "rate limit reached")
        let start = Date()
        while goal(c, g).backgroundProblems == nil, Date().timeIntervalSince(start) < 3 {
            c.viewRefresh.keyPressed(); try await Task.sleep(nanoseconds: 20_000_000)
            // What the run loop does before each frame.
            c.projection.applyIfStale(deferringWhileTyping: true)
        }
        XCTAssertTrue(c.viewRefresh.typing, "still typing")
        XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    /// Not typing: a change's reconcile runs at once, as before.
    @MainActor func testWithoutTypingAChangesReconcileRunsAtOnce() async throws {
        let (c, g, lead, _) = try fixture()
        c.reconcileBackgroundGoals()
        fail(c, lead, turn: "turn-1", message: "rate limit reached")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped])
    }

    /// "Notify once" is kept in the saved goal: reopening ymux with the same problem adds no
    /// entry and notifies nothing.
    @MainActor func testAProblemDoesntNotifyAgainAfterARelaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-background-relaunch-" + UUID().uuidString)
        let g = try { () throws -> String in
            let (c, g, lead, heard) = try fixture(root: root)
            fail(c, lead, turn: "turn-1", message: "disk full")
            c.reconcileBackgroundGoals()
            XCTAssertEqual(heard.entries.count, 1)
            c.flushSaves()
            return g
        }()
        let reopened = try Coordinator(directory: root.appendingPathComponent("data"))
        var heard = 0
        _ = reopened.addAgentPostListener { _, entry in if GoalNotification.isBackgroundAlert(entry) { heard += 1 } }
        XCTAssertFalse(reopened.reconcileBackgroundGoals(), "the same problem, already recorded")
        XCTAssertEqual(heard, 0)
        XCTAssertEqual(alerts(reopened, g).count, 1)
        XCTAssertFalse(inBackground(reopened, g), "still out of Background with its reason")
    }

    /// An interrupted lead is resumed by ymux when the provider confirms it (an update for the
    /// lead): while that's pending, nothing is wrong. Once nothing will resume it, it surfaces.
    @MainActor func testAnInterruptedLeadSurfacesOnlyWhenNothingWillResumeIt() throws {
        let (c, g, lead, heard) = try fixture()
        let i = session(c, lead)
        c.state.sessions[i].lastOutcome = "interrupted"; c.state.sessions[i].reportedTurnID = "turn-1"; c.state.sessions[i].reportedTurnStatus = "interrupted"
        c.state.goals![0].reviewState = "pending"
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g), "an update will start the lead's next turn")
        XCTAssertEqual(hosts(c).first!.projection.goals[g]?.busy, true)
        c.state.goals![0].reviewState = "none"
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(reason(c, g), "The lead agent was interrupted, and no agent is working on the goal.")
        XCTAssertEqual(heard.entries.count, 1)
    }

    // MARK: An interrupted lead and a consistent wait (#384)

    @MainActor private func interrupt(_ c: Coordinator, _ id: String, turn: String) {
        let i = session(c, id)
        c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle"
        // What a reconnect leaves: the status says interrupted, and a later disconnect replaced the text.
        c.state.sessions[i].lastOutcome = "Claude terminal disconnected; refresh to resume and reconcile before dispatch"
        c.state.sessions[i].reportedTurnID = turn; c.state.sessions[i].reportedTurnStatus = "interrupted"
    }
    @MainActor private func externalWait(_ c: Coordinator, _ id: String, lead: String, turn: String?, checks: [Object]? = nil) throws {
        let next = ISO8601DateFormatter().string(from: Date().addingTimeInterval(2 * 86400))
        c.state.sessions[session(c, lead)].activeTurn = turn
        _ = try c.updateGoal(managerID: lead, args: ["goal_id": id, "expected_revision": goal(c, id).revision, "work_state": "external",
                                                     "external_checks": checks ?? [["condition": "New version", "check_method": "Read the page", "next_check_at": next]]], automaticOwner: true)
        c.state.sessions[session(c, lead)].activeTurn = nil
    }
    @MainActor private func bind(_ c: Coordinator, turn: String, reason: String = "An external condition is due for checking") {
        var event = GoalReviewEvent(reason: reason, generation: 1, observedRevision: 1); event.delivery = "consumed"; event.turnID = turn
        c.state.goals![0].reviewEvents = [event]
    }

    /// The issue's goal: the lead recorded a wait, then its turn was cut off. The next check
    /// starts its next turn, so the goal stays in Background and nothing notifies.
    @MainActor func testAnInterruptedLeadThatRecordedItsWaitKeepsTheGoalInBackground() throws {
        let (c, g, lead, heard) = try fixture()
        bind(c, turn: "turn-1")
        try externalWait(c, g, lead: lead, turn: "turn-1")
        bind(c, turn: "turn-1")
        interrupt(c, lead, turn: "turn-1")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g)); XCTAssertNil(goal(c, g).backgroundProblems); XCTAssertEqual(heard.entries.count, 0)
        XCTAssertEqual(c.state.sessions[0].reportedTurnStatus, "interrupted", "the session still shows it")

        // The check comes due: ymux is about to ask, so that isn't the old interruption coming back.
        c.state.goals![0].checks[0].nextCheck = Date().addingTimeInterval(-60)
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g)); XCTAssertEqual(heard.entries.count, 0)
        try c.reconcileGoals()
        XCTAssertEqual(goal(c, g).reviewState, "pending")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
        // Its turn starts and succeeds: the old interruption is over.
        c.state.goals![0].reviewState = "none"
        let i = session(c, lead)
        c.state.sessions[i].activeTurn = "turn-2"; c.state.sessions[i].activity = "Running"
        c.reconcileBackgroundGoals()
        c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle"; c.state.sessions[i].lastOutcome = "completed"
        c.state.sessions[i].reportedTurnID = "turn-2"; c.state.sessions[i].reportedTurnStatus = "completed"
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g)); XCTAssertEqual(heard.entries.count, 0)
        XCTAssertFalse((goal(c, g).ledgerEntries ?? []).contains { $0.body.contains("Background") })
    }

    /// ymux asked about a due check and that turn was cut off before it recorded anything.
    @MainActor func testADueCheckTheInterruptedLeadDidntAnswerSurfaces() throws {
        let (c, g, lead, heard) = try fixture()
        try externalWait(c, g, lead: lead, turn: "turn-1")
        c.state.goals![0].checks[0].nextCheck = Date().addingTimeInterval(-600)
        c.state.goals![0].checks[0].requestedAt = Date().addingTimeInterval(-60)
        interrupt(c, lead, turn: "turn-2")
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(reason(c, g), "The lead agent was interrupted, and no agent is working on the goal.")
        XCTAssertEqual(heard.entries.count, 1)
        // One due check among future ones is enough.
        var later = goal(c, g).checks[0]; later.id = "later"; later.nextCheck = Date().addingTimeInterval(3600); later.requestedAt = nil
        c.state.goals![0].checks.insert(later, at: 0)
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        // It records the check at last.
        try externalWait(c, g, lead: lead, turn: "turn-3")
        interrupt(c, lead, turn: "turn-3")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
    }

    /// The wait is an earlier turn's. A turn that was handling what ymux sent it (a user's
    /// message, a watch's event) and recorded nothing leaves that unhandled, so it surfaces.
    /// A turn of the lead's own, such as a background shell's notification, doesn't.
    @MainActor func testAWaitFromAnEarlierTurnHidesOnlyATurnThatHadNothingToHandle() throws {
        let (c, g, lead, heard) = try fixture()
        try externalWait(c, g, lead: lead, turn: "turn-1")
        interrupt(c, lead, turn: "turn-2")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g)); XCTAssertEqual(heard.entries.count, 0)
        bind(c, turn: "turn-2", reason: "User message addressed directly to this goal")
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g)); XCTAssertEqual(heard.entries.count, 1)
        // Another turn's event doesn't count.
        bind(c, turn: "turn-1")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
        // Feedback delivered during the turn that the lead hasn't acknowledged does.
        var update = SupervisorUpdate(sourceID: "human", managerID: lead, kind: "Goal message", detail: "Stop, use the other page")
        update.goalID = g; update.delivery = "delivered"
        c.state.supervisorUpdates = [update]
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        c.state.supervisorUpdates = []
        // A goal saved by an older ymux doesn't say which turn updated it.
        c.state.goals![0].leadUpdateTurnID = nil
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
        bind(c, turn: "turn-2")
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
    }

    /// ymux polls a watched check itself, so it keeps the wait while its polls work.
    @MainActor func testAWatchedCheckKeepsTheWaitWhileItsPollsWork() throws {
        let (c, g, lead, _) = try fixture()
        let next = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        try externalWait(c, g, lead: lead, turn: "turn-1", checks: [
            ["condition": "Review", "check_method": "gh", "next_check_at": next, "pr_watch": ["url": "https://github.com/o/r/pull/1"]],
            ["condition": "Issues", "check_method": "gh", "next_check_at": next, "issue_watch": ["repo": "https://github.com/o/r"]],
        ])
        for i in 0..<2 { c.state.goals![0].checks[i].nextCheck = Date().addingTimeInterval(-600); c.state.goals![0].checks[i].requestedAt = Date().addingTimeInterval(-500) }
        interrupt(c, lead, turn: "turn-1")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
        c.state.goals![0].checks[1].issueWatch?.watch.failures = LineWatch.failureLimit
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g), "nothing would wake the lead")
        c.state.goals![0].checks[1].nextCheck = Date().addingTimeInterval(600)
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
    }

    /// Waiting on the user's action isn't a problem either; without one it is. Work of the
    /// lead's own and a failed turn surface as before.
    @MainActor func testOnlyAConsistentWaitHidesTheInterruption() throws {
        let (c, g, lead, heard) = try fixture()
        c.state.goals![0].workState = "human"; c.state.goals![0].humanActions = ["Approve the restore"]
        interrupt(c, lead, turn: "turn-1")
        c.reconcileBackgroundGoals()
        XCTAssertNil(goal(c, g).backgroundProblems)
        XCTAssertEqual(heard.entries.count, 0)
        for (state, actions, checks) in [("human", [String](), 0), ("external", [], 0), ("agent", [], 1), ("agent", ["Approve"], 0)] {
            c.state.goals![0].workState = state; c.state.goals![0].humanActions = actions
            c.state.goals![0].checks = checks == 0 ? [] : [GoalCheck(condition: "x", method: "y", nextCheck: Date().addingTimeInterval(3600))]
            c.reconcileBackgroundGoals()
            XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.agentStopped], "\(state) \(actions) \(checks)")
        }
        c.state.goals![0].humanActions = []
        try externalWait(c, g, lead: lead, turn: "turn-2")
        interrupt(c, lead, turn: "turn-2")
        c.reconcileBackgroundGoals()
        XCTAssertNil(goal(c, g).backgroundProblems)
        fail(c, lead, turn: "turn-2", message: "rate limit reached")
        c.reconcileBackgroundGoals()
        XCTAssertEqual(reason(c, g), "The lead agent's last turn failed: rate limit reached, and no agent is working on the goal.")
        // A goal that isn't in the background has no such problems at all.
        interrupt(c, lead, turn: "turn-2"); c.state.goals![0].workState = "agent"
        c.state.goals![0].background = nil; c.state.goals![0].backgroundProblems = nil
        XCTAssertTrue(c.view.backgroundProblems(goal(c, g)).isEmpty)
        XCTAssertFalse(c.reconcileBackgroundGoals())
    }

    /// A worker's error goes to its lead in a report, which handles it. Only a worker no lead
    /// would hear of (none on its goal or above) brings the goal out.
    @MainActor func testAWorkersErrorSurfacesOnlyWhenNoLeadWouldHearOfIt() throws {
        let (c, g, lead, _) = try fixture()
        var w = Session(projectID: c.state.sessions[0].projectID, title: "Backup worker", workspace: c.state.sessions[0].workspace)
        w.parentID = lead; w.goalID = g; w.threadID = "worker"
        c.state.sessions.append(w)
        fail(c, w.id, turn: "w-1", message: "permission denied")
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g), "its lead has (or will get) the report")
        c.state.sessions[session(c, lead)].archived = true
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(reason(c, g), "Backup worker stopped with an error: permission denied, and the goal has no lead to handle it.")
    }

    /// A lead that couldn't start, until it can.
    @MainActor func testALeadThatCouldntStartSurfaces() throws {
        let (c, g, _, heard) = try fixture()
        c.state.goals![0].ownerSetupError = "The project folder is missing"
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(goal(c, g).backgroundProblems?.map(\.kind), [BackgroundProblem.ownerSetup])
        let setup = try XCTUnwrap(goal(c, g).backgroundProblems?.first)
        XCTAssertFalse(setup.canDismiss)
        XCTAssertThrowsError(try c.dismissBackgroundProblem(g, key: setup.key))
        XCTAssertEqual(reason(c, g), "The lead agent couldn't start: The project folder is missing")
        XCTAssertEqual(heard.entries.count, 1)
        XCTAssertEqual(HostService(model: c, hostName: "t", ymuxVersion: "9").summaries()[g]?.attentionNoteInProblem, true)
        c.state.goals![0].ownerSetupError = nil
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
    }

    /// Needing the user brings it out and marks the run as surfaced; it goes back after.
    @MainActor func testNeedingTheUserRoundTrip() throws {
        let (c, g, _, _) = try fixture()
        c.state.goals![0].workState = "human"; c.state.goals![0].humanActions = ["Approve the restore"]
        c.reconcileBackgroundGoals()
        XCTAssertFalse(inBackground(c, g))
        XCTAssertEqual(MergedSidebar.statusSections(hosts(c)).first { $0.phase == .needsYou }?.nodes.map(\.id), [g])
        XCTAssertEqual(goal(c, g).surfacedFromBackground, true)
        XCTAssertNil(goal(c, g).backgroundProblems, "needing the user isn't a problem")
        c.state.goals![0].workState = "agent"; c.state.goals![0].humanActions = []
        c.reconcileBackgroundGoals()
        XCTAssertTrue(inBackground(c, g))
    }

    /// A background schedule that skips a run because the last run is still open brings that
    /// run out, says so, notifies once (however many runs it skips), and the next run clears it.
    @MainActor func testASkippedScheduledRunSurfacesTheOpenRun() throws {
        let (c, _, _, heard) = try fixture()
        c.state.goals = []; c.state.sessions = []
        var item = ScheduledGoal(schedule: GoalRepeat(kind: .interval, start: Date().addingTimeInterval(600), everyMinutes: 60))
        item.title = "Daily digest {{timestamp}}"; item.background = true
        let saved = try c.saveScheduledGoal(item, expectedRevision: nil)
        c.runDueScheduledGoals(now: saved.nextRun!.addingTimeInterval(60))
        let run = try XCTUnwrap(c.state.goals?.first).id
        func skipped() -> [BackgroundProblem] { (goal(c, run).backgroundProblems ?? []).filter { $0.kind == BackgroundProblem.runSkipped } }
        c.reconcileBackgroundGoals()
        XCTAssertTrue(skipped().isEmpty)

        let second = c.scheduledGoals[0].nextRun!.addingTimeInterval(60)
        c.runDueScheduledGoals(now: second)
        XCTAssertEqual(c.scheduledGoals[0].skippedRunAt, second); XCTAssertEqual(c.scheduledGoals[0].skippedRuns, 1)
        c.reconcileBackgroundGoals()
        XCTAssertEqual(skipped().count, 1)
        XCTAssertTrue(skipped()[0].reason.hasPrefix("Its schedule “Daily digest …” skipped a run at "), skipped()[0].reason)
        XCTAssertFalse(inBackground(c, run), "the open run leaves Background")
        let notified = heard.entries.filter { $0.body.contains("skipped") }.count
        XCTAssertEqual(notified, 1)

        c.runDueScheduledGoals(now: c.scheduledGoals[0].nextRun!.addingTimeInterval(60))
        c.reconcileBackgroundGoals()
        XCTAssertTrue(skipped()[0].reason.contains("skipped 2 runs, the latest at"), skipped()[0].reason)
        XCTAssertEqual(heard.entries.filter { $0.body.contains("skipped") }.count, 1, "the same open run: no second notification")

        let skippedKey = skipped()[0].key
        XCTAssertTrue(try c.dismissBackgroundProblem(run, key: skippedKey))
        XCTAssertTrue(skipped().isEmpty)
        XCTAssertTrue(inBackground(c, run))
        c.runDueScheduledGoals(now: c.scheduledGoals[0].nextRun!.addingTimeInterval(60))
        c.reconcileBackgroundGoals()
        XCTAssertTrue(skipped()[0].reason.contains("skipped 3 runs"))
        XCTAssertNotEqual(skipped()[0].key, skippedKey)
        XCTAssertNil(goal(c, run).dismissedBackgroundProblemKeys)
        XCTAssertEqual(heard.entries.filter { $0.body.contains("skipped") }.count, 2, "The next skip after a dismissal notifies")

        // The run closes; the next one starts and the schedule forgets the skips.
        try c.setGoalStatus(run, status: "done")
        c.runDueScheduledGoals(now: c.scheduledGoals[0].nextRun!.addingTimeInterval(60))
        XCTAssertNil(c.scheduledGoals[0].skippedRunAt); XCTAssertNil(c.scheduledGoals[0].skippedRuns)
        c.reconcileBackgroundGoals()
        XCTAssertNil(goal(c, run).backgroundProblems, "a closed goal has no problems")
    }

    /// A run its lead closes without ever needing the user is in Background's closed runs, not
    /// in Done. One that needed the user (or had a problem) before closing, and one the user
    /// closed, are in Done; reopening clears the mark.
    @MainActor func testRunsTheLeadClosesQuietlyStayOutOfDone() throws {
        let (c, quiet, lead, _) = try fixture()
        func close(_ id: String, by leadID: String) throws {
            _ = try c.updateGoal(managerID: leadID, args: ["goal_id": id, "expected_revision": goal(c, id).revision, "status": "done",
                                                          "completion_evidence": "Nothing found", "ledger_message": "Nothing new."], automaticOwner: true)
        }
        func add(_ title: String) -> (String, String) {
            var s = Session(projectID: c.state.sessions[0].projectID, title: "Lead " + title, workspace: c.state.sessions[0].workspace, manager: true)
            s.threadID = "t-" + title
            var g = Goal(managerID: s.id, title: title); g.background = true; g.projectIDs = [s.projectID]; g.workState = "agent"; g.automaticOwner = true
            g.completionEvidence = "x"; g.coordinatorGeneration = 1; s.coordinatorGoalID = g.id; s.coordinatorGeneration = 1
            c.state.sessions.append(s); c.state.goals!.append(g)
            return (g.id, s.id)
        }
        try close(quiet, by: lead)
        XCTAssertEqual(goal(c, quiet).closedInBackground, true)

        let (asked, askedLead) = add("Asked the user")
        let i = c.state.goals!.firstIndex { $0.id == asked }!
        c.state.goals![i].workState = "human"; c.state.goals![i].humanActions = ["Approve"]
        c.reconcileBackgroundGoals()
        c.state.goals![i].workState = "agent"; c.state.goals![i].humanActions = []
        try close(asked, by: askedLead)
        XCTAssertNil(goal(c, asked).closedInBackground, "it surfaced before it closed")

        let (mine, _) = add("Closed by me")
        try c.setGoalStatus(mine, status: "done")
        XCTAssertNil(goal(c, mine).closedInBackground)

        let sidebar = hosts(c)
        XCTAssertEqual(MergedSidebar.backgroundHistory(sidebar).map(\.id), [quiet])
        XCTAssertEqual(Set(MergedSidebar.done(sidebar).map(\.id)), [asked, mine])
        XCTAssertTrue(c.projection.goals[quiet]!.closedInBackground)
        XCTAssertEqual(HostService(model: c, hostName: "t", ymuxVersion: "9").summaries()[quiet]?.closedInBackground, true)
        XCTAssertNil(HostService(model: c, hostName: "t", ymuxVersion: "9").summaries()[mine]?.closedInBackground)

        // The user reopens the quiet run and closes it themselves: Done as usual.
        try c.setGoalStatus(quiet, status: "active"); try c.setGoalStatus(quiet, status: "done")
        XCTAssertNil(goal(c, quiet).closedInBackground)
        XCTAssertTrue(MergedSidebar.done(hosts(c)).map(\.id).contains(quiet))
    }

    /// A remote Mac reads the same: the workspace goal carries the problems and the closed-run
    /// mark (feature `goal.background.activity`), and maps back into the goal this Mac places.
    @MainActor func testTheHostAPICarriesWhatPlacesTheGoal() throws {
        let (c, g, lead, _) = try fixture()
        fail(c, lead, turn: "t", message: "boom")
        c.reconcileBackgroundGoals()
        let service = HostService(model: c, hostName: "t", ymuxVersion: "9")
        XCTAssertTrue(service.features.contains(HostAPI.Feature.goalBackgroundActivity.rawValue))
        let wire = HostWorkspaceMapping.goal(goal(c, g))
        XCTAssertEqual(wire.backgroundProblems?.map(\.reason), goal(c, g).backgroundProblems?.map(\.reason))
        let back = HostWorkspaceMapping.goal(wire, entries: [])
        XCTAssertEqual(back.backgroundProblems, goal(c, g).backgroundProblems)
        var closed = goal(c, g); closed.closedInBackground = true
        XCTAssertEqual(HostWorkspaceMapping.goal(HostWorkspaceMapping.goal(closed), entries: []).closedInBackground, true)
        // An older phone or Mac decodes the summary without the new fields. (The host service
        // reads the sidebar's projection once it's up to date, as `hosts` brings it.)
        _ = hosts(c)
        let json = try JSONEncoder().encode(service.summaries()[g]!)
        XCTAssertEqual(try JSONDecoder().decode(HostAPI.GoalSummary.self, from: json).backgroundProblem, reason(c, g))
    }
}
