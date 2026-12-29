import XCTest
@testable import YmuxCore

/// "ymux couldn't confirm the lead agent received its last update" is only for a
/// send whose outcome really is unknown (#238). An update that reached the lead
/// shows nothing, and one that was refused waits and goes out again.
final class GoalDeliveryOutcomeTests: XCTestCase {
    @MainActor private func fixture(provider: AgentProvider = .codex) throws -> (Coordinator, URL, Goal, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-delivery-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        var front = Session(projectID: root.path, title: "Front", workspace: root.path, manager: true); front.threadID = "front-thread"
        c.state.sessions = [front]
        c.projects = [Project(name: "Fixture", path: root.path, workspaces: [])]
        let goal = try c.updateGoal(managerID: front.id, args: ["title": "One", "project_ids": [root.path]])
        var lead = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        lead.parentID = front.id; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1; lead.threadID = "lead-thread"
        if provider == .claude {
            lead.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
            c.claudePlugins[lead.id] = root.appendingPathComponent("binding")
            c.claudeReady.insert(lead.id); c.claudeHeartbeats[lead.id] = Date()
        }
        c.state.sessions.append(lead)
        try c.activateGoalCoordinator(goal.id, coordinatorID: lead.id, expectedRevision: goal.revision)
        return (c, root, c.state.goals![0], lead)
    }
    /// Answers as the plugin would once a command is queued, returning its id and operation.
    @MainActor private func nextCommand(_ c: Coordinator, _ lead: Session) async throws -> (id: String, operation: String) {
        for _ in 0..<500 {
            c.claudeHeartbeats[lead.id] = Date()
            if let command = c.claudeCommands[lead.id]?.first { return (string(command["id"]), string(command["operation"])) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw YmuxError.message("No command was queued")
    }
    @MainActor private func plugin(_ c: Coordinator, _ lead: Session, _ operation: String, _ body: Object) async throws {
        var body = body; body["binding"] = "binding"
        _ = try await c.claudeRequest(lead.id, operation: operation, body: body)
    }
    @MainActor private func event(_ c: Coordinator, _ lead: Session, _ kind: String, turn: String, _ extra: Object = [:]) async throws {
        try await plugin(c, lead, "event", ["kind": kind, "threadId": lead.threadID, "turnId": turn].merging(extra) { a, _ in a })
    }
    @MainActor private func assertNoWarning(_ c: Coordinator, line: UInt = #line) {
        let goal = c.state.goals![0]
        XCTAssertNotEqual(goal.reviewState, "unknown", line: line)
        XCTAssertFalse(c.attentionNote(goal)?.contains("couldn't confirm") ?? false, line: line)
    }

    // MARK: Reached the lead

    @MainActor func testAnotherTurnEndingDuringASuccessfulSendDoesNotWarn() async throws {
        let (c, root, _, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(delayTurns: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let dispatch = Task { try await c.deliverGoalReviews() }
        for _ in 0..<100 { if c.state.goals![0].reviewState == "sending" { break }; try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(c.state.goals![0].reviewState, "sending")
        c.recordCompletion(sessionID: lead.id, turn: ["id": "earlier-turn", "status": "interrupted", "items": []])
        assertNoWarning(c)
        try await dispatch.value
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["delivered"])
        XCTAssertEqual(c.state.goals![0].reviewEvents?.first?.turnID, "fixture-turn")
        assertNoWarning(c)
    }
    @MainActor func testAClaudeTurnThatFinishesBeforeItsAcknowledgementDoesNotWarn() async throws {
        let (c, root, _, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = Task { try await c.deliverGoalReviews() }
        let command = try await nextCommand(c, lead)
        try await event(c, lead, "started", turn: "short-turn")
        try await event(c, lead, "completed", turn: "short-turn", ["answer": "Done"])
        try await plugin(c, lead, "ack", ["id": command.id, "result": ["turn": ["id": "short-turn"]]])
        try await dispatch.value
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["consumed"], "Nothing will report this turn again")
        XCTAssertEqual(c.state.sessions.first { $0.id == lead.id }?.activity, "Idle")
        assertNoWarning(c)
    }
    @MainActor func testAClaudeReconnectDuringATurnThatHadItsUpdateDoesNotWarn() async throws {
        let (c, root, _, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = Task { try await c.deliverGoalReviews() }
        let command = try await nextCommand(c, lead)
        try await event(c, lead, "started", turn: "running-turn")
        try await plugin(c, lead, "ack", ["id": command.id, "result": ["turn": ["id": "running-turn"]]])
        try await dispatch.value
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["delivered"])
        try await plugin(c, lead, "ready", ["threadId": lead.threadID])
        // A new process, and the turn's end never came: whether it handled the update is unknown, so it goes again (#406).
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["pending"])
        assertNoWarning(c)
    }
    /// The reported case: a reply to a running Claude lead stops its turn and starts another.
    @MainActor func testReplyingToARunningClaudeLeadDoesNotWarnAndTheNextReplyIsNotHeldUp() async throws {
        let (c, root, goal, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        c.state.goals?[0].automaticOwner = true; c.state.goals?[0].workState = "agent"; c.state.goals?[0].reviewState = "none"
        for j in c.state.goals![0].reviewEvents!.indices { c.state.goals?[0].reviewEvents?[j].delivery = "consumed" }
        // An earlier update reached the turn that the reply will stop.
        var earlier = GoalReviewEvent(reason: "Earlier update", generation: 1, observedRevision: 1); earlier.delivery = "delivered"; earlier.turnID = "first-turn"
        c.state.goals?[0].reviewEvents?.append(earlier)
        try await event(c, lead, "started", turn: "first-turn")
        let index = c.state.sessions.firstIndex { $0.id == lead.id }!
        c.state.sessions[index].activity = "Running"; c.state.sessions[index].activeTurn = "first-turn"

        try c.sendGoalMessage(goal.id, text: "First reply", caller: "human")
        let interrupt = try await nextCommand(c, lead)
        XCTAssertEqual(interrupt.operation, "interrupt")
        XCTAssertEqual(c.state.goals![0].reviewState, "sending")
        assertNoWarning(c)   // A normal send in progress isn't in doubt.
        try await event(c, lead, "completed", turn: "first-turn", ["aborted": true])
        assertNoWarning(c)
        try await plugin(c, lead, "ack", ["id": interrupt.id, "result": [:] as Object])
        var prompt = try await nextCommand(c, lead)
        for _ in 0..<500 where prompt.operation != "prompt" { try await Task.sleep(for: .milliseconds(5)); prompt = try await nextCommand(c, lead) }
        XCTAssertEqual(prompt.operation, "prompt")
        try await event(c, lead, "started", turn: "second-turn")
        try await plugin(c, lead, "ack", ["id": prompt.id, "result": ["turn": ["id": "second-turn"]]])
        for _ in 0..<500 where c.state.goals![0].reviewState == "sending" { try await Task.sleep(for: .milliseconds(5)) }

        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        assertNoWarning(c)
        XCTAssertFalse(c.state.goals![0].reviewEvents!.contains { ["unknown", "sending"].contains($0.delivery) })
        XCTAssertEqual(c.state.goals![0].reviewEvents!.last?.turnID, "second-turn", "Bound to the turn that has the reply, not the one it stopped")
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
        XCTAssertFalse(c.state.goals![0].repairRequested, "A turn ymux stopped to steer keeps the goal's one repair request")

        for _ in 0..<500 where c.goalWorkTasks[goal.id] != nil { try await Task.sleep(for: .milliseconds(5)) }
        try c.sendGoalMessage(goal.id, text: "Second reply", caller: "human")
        let second = try await nextCommand(c, lead)
        XCTAssertEqual(second.operation, "interrupt", "The second reply goes straight out")
        try await event(c, lead, "completed", turn: "second-turn", ["aborted": true])
        try await plugin(c, lead, "ack", ["id": second.id, "result": [:] as Object])
        let last = try await nextCommand(c, lead)
        try await event(c, lead, "started", turn: "third-turn")
        try await plugin(c, lead, "ack", ["id": last.id, "result": ["turn": ["id": "third-turn"]]])
        for _ in 0..<500 where c.goalWorkTasks[goal.id] != nil { try await Task.sleep(for: .milliseconds(5)) }
        assertNoWarning(c)
    }
    /// The turn did get its update, and stopping isn't a reason to start the lead again.
    @MainActor func testAnInterruptedOrFailedTurnDoesNotStartAnother() async throws {
        for status in ["interrupted", "failed"] {
            let (c, root, _, lead) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
            c.state.goals?[0].automaticOwner = true; c.state.goals?[0].workState = "agent"; c.state.goals?[0].reviewState = "none"
            var sent = GoalReviewEvent(reason: "Update", generation: 1, observedRevision: 1); sent.delivery = "delivered"; sent.turnID = "turn"
            c.state.goals?[0].reviewEvents = [sent]
            c.recordCompletion(sessionID: lead.id, turn: ["id": "turn", "status": status, "items": []])
            let generation = c.state.goals![0].reviewGeneration
            try c.reconcileGoals()
            XCTAssertEqual(c.state.goals![0].reviewGeneration, generation, status)
            XCTAssertEqual(c.state.goals![0].reviewState, "none", status)
            assertNoWarning(c)
        }
    }

    // MARK: Refused

    @MainActor func testAnUpdateHeldByAModelChangeStaysQueued() async throws {
        let (c, root, _, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.switchingModels.insert(lead.id)
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertTrue(c.state.receipts.isEmpty)
        assertNoWarning(c)
        c.switchingModels.remove(lead.id)
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.map(\.state), ["Accepted"])
    }
    @MainActor func testAFailureBeforeAnyRequestStaysQueued() async throws {
        let (c, root, _, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        // send() checks this only after it starts, past the delivery guards.
        c.restoringSessionIDs.insert(lead.id)
        let dispatch = Task { try await c.deliverGoalReviews() }
        for _ in 0..<100 { if c.state.goals![0].reviewState == "sending" { break }; try await Task.sleep(for: .milliseconds(1)) }
        c.switchingModels.insert(lead.id); c.restoringSessionIDs.remove(lead.id)
        try await dispatch.value
        XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["pending"])
        assertNoWarning(c)
    }
    @MainActor func testClaudeRefusingAPromptKeepsTheUpdateAndTheSessionState() async throws {
        let (c, root, _, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        let revision = c.state.sessions.first { $0.id == lead.id }!.revision
        let dispatch = Task { try await c.deliverGoalReviews() }
        let command = try await nextCommand(c, lead)
        try await plugin(c, lead, "ack", ["id": command.id, "error": "Error: Claude is busy; prompt was not submitted"])
        try await dispatch.value
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["pending"])
        XCTAssertEqual(c.state.receipts.map(\.state), ["Not delivered"])
        let session = c.state.sessions.first { $0.id == lead.id }!
        XCTAssertEqual(session.activity, "Idle"); XCTAssertEqual(session.revision, revision)
        assertNoWarning(c)
    }
    /// A review refused because Claude Code starts a turn by itself goes out when that
    /// turn ends, and isn't sent at all while ymux knows the turn is coming (#378).
    @MainActor func testAReviewWaitsForTheTurnClaudeStartsItselfAndIsNotLost() async throws {
        let (c, root, _, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        let refused = Task { try await c.deliverGoalReviews() }
        let first = try await nextCommand(c, lead)
        try await plugin(c, lead, "ack", ["id": first.id, "error": "Error: Claude is busy; prompt was not submitted"])
        try await refused.value
        XCTAssertEqual(c.state.receipts.map(\.state), ["Not delivered"])

        c.updateRetry[lead.id] = nil
        try await plugin(c, lead, "poll", ["threadId": lead.threadID, "starting": true])
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.count, 1, "held while the turn is starting"); XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertNil(c.goalAttentionKind(c.state.goals![0]))
        try await event(c, lead, "started", turn: "notification-turn")
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.count, 1)
        try await event(c, lead, "completed", turn: "notification-turn", ["answer": "Processed"])
        XCTAssertEqual(c.claudeStartingTurns, [])

        let sent = Task { try await c.deliverGoalReviews() }
        let second = try await nextCommand(c, lead)
        try await plugin(c, lead, "ack", ["id": second.id, "result": ["turn": ["id": "review-turn"]]])
        try await sent.value
        XCTAssertEqual(c.state.receipts.map(\.state), ["Not delivered", "Accepted"])
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        assertNoWarning(c)
    }
    /// A dispatch whose outcome stays unknown leaves a turn that started meanwhile
    /// running, and the plugin's heartbeat repairs one that was hidden (#378).
    @MainActor func testAnUncertainDispatchDoesNotHideARunningTurn() async throws {
        let (c, root, _, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        func session() -> Session { c.state.sessions.first { $0.id == lead.id }! }
        let dispatch = Task { try await c.deliverGoalReviews() }
        let command = try await nextCommand(c, lead)
        try await event(c, lead, "started", turn: "notification-turn")
        try await plugin(c, lead, "ack", ["id": command.id, "unknown": true])
        try await dispatch.value
        XCTAssertEqual(c.state.receipts.map(\.state), ["Outcome unknown"])
        XCTAssertEqual(session().activity, "Running"); XCTAssertEqual(session().activeTurn, "notification-turn")
        XCTAssertEqual(c.goalWork(c.state.goals![0]).map(\.id), [lead.id])
        XCTAssertNotEqual(c.goalAttentionKind(c.state.goals![0]), .nextStepMissing)

        // Only the turn the plugin reports is restored, and only from Unknown.
        func heartbeat(_ turn: Any) async throws { try await plugin(c, lead, "poll", ["threadId": lead.threadID, "turnId": turn]) }
        c.state.sessions[c.state.sessions.firstIndex { $0.id == lead.id }!].activity = "Unknown"
        try await heartbeat(NSNull()); XCTAssertEqual(session().activity, "Unknown")
        try await heartbeat("another-turn"); XCTAssertEqual(session().activity, "Unknown")
        try await heartbeat("notification-turn"); XCTAssertEqual(session().activity, "Running")
        XCTAssertEqual(c.goalWork(c.state.goals![0]).map(\.id), [lead.id])
    }
    /// Without any turn, an uncertain dispatch still leaves the session unknown.
    @MainActor func testAnUncertainDispatchWithNoTurnIsUnknown() async throws {
        let (c, root, _, lead) = try fixture(provider: .claude); defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = Task { try await c.deliverGoalReviews() }
        let command = try await nextCommand(c, lead)
        try await plugin(c, lead, "ack", ["id": command.id, "unknown": true])
        try await dispatch.value
        XCTAssertEqual(c.state.sessions.first { $0.id == lead.id }!.activity, "Unknown")
    }
    @MainActor func testReviewOverflowKeepsRetryUntilAcknowledged() throws {
        let (c, root, goal, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var feedback = SupervisorUpdate(sourceID: "human", managerID: lead.id, kind: "Review comment", detail: "<review_comment>")
        feedback.goalID = goal.id
        let handled = try c.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                                  "completion_evidence": "Ready for review"])
        XCTAssertEqual(handled.reviewState, "none")
        // The review prompt fit only part of the feedback. The next
        // delivery can carry the rest without a new review event.
        c.state.supervisorUpdates = [feedback]
        c.updateRetry[lead.id] = (3, .distantFuture, "refused")
        try c.reconcileGoals()
        XCTAssertNotNil(c.updateNotSentNote(handled))
        try c.acknowledgeInbox(lead.id, ids: [feedback.id])
        XCTAssertNil(c.updateNotSentNote(handled))
        XCTAssertNil(c.updateRetry[lead.id])
    }

    @MainActor func testConsumedReviewClearsRetryOnlyAfterManagersLastPendingGoal() throws {
        let (c, root, _, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = c.state.sessions[0].id
        func pending(_ title: String) throws -> Goal {
            let g = try c.updateGoal(managerID: manager, args: ["title": title, "project_ids": [root.path]])
            c.queueGoalReview(g.id, reason: "Check", tracked: true)
            return try c.ownedGoal(g.id, managerID: manager)
        }
        func consume(_ g: Goal) throws -> Goal {
            try c.updateGoal(managerID: manager, args: ["goal_id": g.id, "expected_revision": g.revision, "ledger_message": "Checked"])
        }
        let first = try pending("First"), second = try pending("Second")
        for _ in 0..<3 { c.noteUpdateNotSent(manager, error: YmuxError.message("Refused")) }
        XCTAssertNotNil(c.updateNotSentNote(first))
        let handled = try consume(first)
        XCTAssertEqual(handled.reviewState, "none")
        XCTAssertNil(c.updateNotSentNote(handled))
        XCTAssertNotNil(c.updateNotSentNote(second))
        XCTAssertEqual(c.updateRetry[manager]?.attempts, 3)
        let done = try consume(second)
        XCTAssertNil(c.updateNotSentNote(done))
        XCTAssertNil(c.updateRetry[manager])
        c.updateRetry[manager] = (3, .distantFuture, "stale")
        XCTAssertNil(c.updateNotSentNote(done))
        try c.reconcileGoals()
        XCTAssertNil(c.updateRetry[manager])
    }

    @MainActor func testRefusedUpdatesWaitThenGoOutAndExplainThemselvesIfItContinues() async throws {
        let (c, root, _, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(refusesTurns: 3); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        for attempt in 1...3 {
            try await c.deliverGoalReviews()
            XCTAssertEqual(c.state.receipts.count, attempt)
            let count = c.state.receipts.count
            try await c.deliverGoalReviews()
            XCTAssertEqual(c.state.receipts.count, count, "Held until the retry time")
            XCTAssertEqual(c.state.sessions.first { $0.id == lead.id }?.activity, "Idle")
            assertNoWarning(c)
            XCTAssertEqual(c.attentionNote(c.state.goals![0])?.contains("Fixture refused this turn") ?? false, attempt == 3)
            c.updateRetry[lead.id]?.next = .distantPast
        }
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.last?.state, "Accepted")
        XCTAssertEqual(c.state.goals![0].reviewState, "none")
        XCTAssertNil(c.updateRetry[lead.id]); XCTAssertNil(c.updateNotSentNote(c.state.goals![0]))
    }
    @MainActor func testARefusedSteerKeepsTheReplyForTheNextDelivery() async throws {
        let (c, root, goal, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(refusesTurns: 1); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.goals?[0].automaticOwner = true; c.state.goals?[0].workState = "agent"
        for j in c.state.goals![0].reviewEvents!.indices { c.state.goals?[0].reviewEvents?[j].delivery = "consumed" }
        c.state.goals?[0].reviewState = "none"
        let index = c.state.sessions.firstIndex { $0.id == lead.id }!
        c.state.sessions[index].activity = "Running"; c.state.sessions[index].activeTurn = "ended-turn"
        let revision = c.state.sessions[index].revision
        c.goalWorkTasks[goal.id] = Task {}  // This test runs the delivery itself.
        try c.sendGoalMessage(goal.id, text: "Keep this reply", caller: "human")
        try await c.deliverGoalFeedback(goal.id)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending")
        XCTAssertEqual(c.state.receipts.map(\.state), ["Not delivered"])
        XCTAssertEqual(c.state.sessions[index].activity, "Running"); XCTAssertEqual(c.state.sessions[index].revision, revision)
        assertNoWarning(c)
        c.updateRetry[lead.id]?.next = .distantPast
        try await c.deliverGoalFeedback(goal.id)
        XCTAssertEqual(c.state.receipts.map(\.state), ["Not delivered", "Accepted"])
        assertNoWarning(c)
    }

    // MARK: Really unknown

    /// #406: a lost response counts as not delivered, and the update goes again, saying it may repeat.
    @MainActor func testADroppedConnectionCountsAsNotDeliveredAndGoesAgain() async throws {
        let (c, root, _, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(dropTurns: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.receipts.map(\.state), ["Outcome unknown"])
        assertNoWarning(c)
        let second = try WebSocketFixture(); defer { withExtendedLifetime(second) {} }
        try await c.client.connect(endpoint: second.endpoint, token: "fixture")
        c.state.sessions[c.state.sessions.firstIndex { $0.id == lead.id }!].activity = "Idle"; c.updateRetry = [:]
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.map(\.state), ["Outcome unknown", "Accepted"])
        XCTAssertTrue(c.state.receipts.last?.detail.hasPrefix(Coordinator.resendNote) == true)
    }
    @MainActor func testADroppedSteerLeavesNoEventInASendingState() async throws {
        let (c, root, goal, lead) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(dropSteers: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.goals?[0].automaticOwner = true; c.state.goals?[0].workState = "agent"; c.state.goals?[0].reviewState = "none"
        let index = c.state.sessions.firstIndex { $0.id == lead.id }!
        c.state.sessions[index].activity = "Running"; c.state.sessions[index].activeTurn = "turn"
        c.goalWorkTasks[goal.id] = Task {}
        try c.sendGoalMessage(goal.id, text: "Reply", caller: "human")
        try await c.deliverGoalFeedback(goal.id)
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertFalse(c.state.goals![0].reviewEvents!.contains { $0.delivery == "sending" })
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending"); XCTAssertEqual(c.state.supervisorUpdates?.first?.uncertainSends, 1)
    }
}
