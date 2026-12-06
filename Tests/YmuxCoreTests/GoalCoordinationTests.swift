import XCTest
@testable import YmuxCore

final class GoalCoordinationTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Session, Goal, Session, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-coordination-test-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var front = Session(projectID: root.path, title: "Front", workspace: root.path, manager: true); front.threadID = "front-thread"
        c.state.sessions = [front]
        c.projects = [Project(name: "Fixture", path: root.path, workspaces: [])]
        let goal = try c.updateGoal(managerID: front.id, args: ["title": "One", "project_ids": [root.path], "human_actions": ["Choose"], "artifacts": [["title": "Reference", "url": "https://example.com/one"]]])
        var worker = Session(projectID: root.path, title: "Worker", workspace: root.path, readOnly: true)
        worker.parentID = front.id; worker.goalID = goal.id; worker.threadID = "worker-thread"
        var coordinator = Session(projectID: root.path, title: "Coordinator", workspace: root.path, manager: true, readOnly: true)
        coordinator.parentID = front.id; coordinator.coordinatorGoalID = goal.id; coordinator.coordinatorGeneration = 1; coordinator.threadID = "coordinator-thread"
        c.state.sessions += [worker, coordinator]
        return (c, root, front, goal, worker, coordinator)
    }
    @MainActor func testAssignmentTransfersIdentityReportsInboxAndFencesPreviousWriter() throws {
        let (c, root, front, goal, worker, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.sendGoalMessage(goal.id, text: "Review this")
        let mailID = c.state.supervisorUpdates!.first!.id
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: c.state.goals![0].revision)
        let assigned = c.state.goals![0]
        XCTAssertEqual(assigned.id, goal.id); XCTAssertEqual(assigned.artifacts, goal.artifacts)
        XCTAssertEqual(assigned.managerID, coordinator.id); XCTAssertEqual(assigned.originManagerID, front.id)
        XCTAssertEqual(c.state.sessions[1].parentID, coordinator.id); XCTAssertEqual(c.state.sessions[1].threadID, worker.threadID); XCTAssertTrue(c.state.sessions[1].readOnly)
        XCTAssertEqual(c.state.supervisorUpdates!.first!.id, mailID); XCTAssertEqual(c.state.supervisorUpdates!.first!.managerID, coordinator.id)
        XCTAssertEqual(c.visibleGoals(for: front.id).map(\.id), [goal.id]); XCTAssertTrue(c.goals(for: front.id).isEmpty)
        XCTAssertThrowsError(try c.updateGoal(managerID: front.id, args: ["goal_id": goal.id, "expected_revision": assigned.revision]))
        XCTAssertNoThrow(try c.validateCoordinatorDispatch(c.state.sessions[1]))
    }
    @MainActor func testSetupRaceDoesNotTransferAfterUserEditAndRetryReusesCandidate() async throws {
        let (c, root, front, goal, _, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.renameGoal(goal.id, title: "Edited", expectedRevision: goal.revision)
        XCTAssertThrowsError(try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision))
        XCTAssertEqual(c.state.goals![0].managerID, front.id)
        let first = try await c.delegateGoal(goal.id, expectedRevision: c.state.goals![0].revision)
        let second = try await c.delegateGoal(goal.id, expectedRevision: -1)
        XCTAssertEqual(first, coordinator.id); XCTAssertEqual(first, second); XCTAssertEqual(c.state.sessions.count, 3)
    }
    @MainActor func testScopeAndGenerationGuardEnforcedAndSnoozeHoldsMessages() throws {
        let (c, root, front, goal, worker, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision)
        XCTAssertThrowsError(try c.validateCoordinatorTool(coordinator, name: "ymux_start_worker", args: ["goal_id": "unrelated"]))
        XCTAssertThrowsError(try c.validateCoordinatorTool(coordinator, name: "ymux_update_goal", args: ["goal_id": "unrelated"]))
        XCTAssertNoThrow(try c.validateCoordinatorTool(coordinator, name: "ymux_update_goal", args: ["title": "Side goal", "detail": "Requested work"]))
        XCTAssertThrowsError(try c.validateCoordinatorTool(coordinator, name: "ymux_inspect_session", args: ["session_id": front.id]))
        XCTAssertThrowsError(try c.validateCoordinatorTool(coordinator, name: "ymux_start_manager", args: [:]))
        XCTAssertNoThrow(try c.validateCoordinatorTool(coordinator, name: "ymux_send_instruction", args: ["session_id": worker.id]))
        try c.setGoalStatus(goal.id, status: "snoozed", until: Date().addingTimeInterval(3600))
        try c.sendGoalMessage(goal.id, text: "Held", caller: front.id)
        XCTAssertTrue((c.inboxResult(coordinator.id)["messages"] as! [Object]).isEmpty)
        XCTAssertThrowsError(try c.validateCoordinatorDispatch(coordinator))
        try c.setGoalStatus(goal.id, status: "active")
        XCTAssertEqual((c.inboxResult(coordinator.id)["messages"] as! [Object]).first?["origin"] as? String, "agent")
        c.state.goals?[0].coordinatorGeneration = 2
        XCTAssertThrowsError(try c.validateCoordinatorTool(coordinator, name: "ymux_list_goals", args: [:]))
        XCTAssertThrowsError(try c.validateCoordinatorDispatch(c.state.sessions[1]))
    }
    @MainActor func testDurableEventSnapshotRaceRecoveryDedupAndResults() throws {
        let (c, root, _, goal, worker, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision)
        let observed = c.state.goals![0]
        c.state.goals?[0].reviewEvents?[0].delivery = "sending"; c.state.goals?[0].reviewState = "sending"
        c.recoverUncertainDeliveries()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending"); XCTAssertEqual(c.state.goals![0].reviewEvents![0].delivery, "pending")
        try c.sendGoalMessage(goal.id, text: "A newer instruction")
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertThrowsError(try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": observed.revision]))
        XCTAssertThrowsError(try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision]))
        try c.acknowledgeInbox(coordinator.id, ids: c.state.supervisorUpdates!.map(\.id))
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision])
        XCTAssertTrue(c.state.goals![0].reviewEvents!.allSatisfy { $0.delivery == "consumed" })
        let turn: Object = ["id": "unique-worker-turn", "status": "completed", "items": [["type": "agentMessage", "text": "Worker result"]]]
        c.recordCompletion(sessionID: worker.id, turn: turn); let count = c.state.goals![0].reviewEvents!.count
        c.recordCompletion(sessionID: worker.id, turn: turn); XCTAssertEqual(c.state.goals![0].reviewEvents!.count, count)
        c.state.goals?[0].reviewEvents?[count - 1].delivery = "delivered"; c.state.goals?[0].reviewEvents?[count - 1].turnID = "coord-turn"
        c.recordCompletion(sessionID: coordinator.id, turn: ["id": "coord-turn", "status": "completed", "items": [["type": "agentMessage", "text": "Published result"]]])
        XCTAssertEqual(c.state.goals![0].coordinatorResult, "Published result"); XCTAssertEqual(c.state.goals![0].reviewEvents![count - 1].delivery, "consumed")
        XCTAssertNotEqual(c.state.goals![0].reviewState, "unknown")
        c.state.goals?[0].reviewEvents?[count - 1].delivery = "delivered"; c.state.goals?[0].reviewEvents?[count - 1].turnID = "cut-turn"
        c.recordCompletion(sessionID: coordinator.id, turn: ["id": "cut-turn", "status": "interrupted", "items": []])
        XCTAssertEqual(c.state.goals![0].reviewEvents![count - 1].delivery, "consumed")
        XCTAssertNotEqual(c.state.goals![0].reviewState, "unknown")
        let loaded = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertEqual(loaded.goals![0].reviewEvents!.map(\.id), c.state.goals![0].reviewEvents!.map(\.id))
        XCTAssertEqual(loaded.sessions.last!.coordinatorGoalID, goal.id)
    }
    @MainActor func testInteractiveQueueFirstAndUnknownGoalDoesNotBlockIndependentGoal() throws {
        let (c, root, front, goal, _, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision)
        c.state.goals?[0].reviewState = "unknown"
        let other = try c.updateGoal(managerID: front.id, args: ["title": "Two"])
        try c.sendGoalMessage(other.id, text: "Quick question")
        XCTAssertEqual(c.reviewManagersInOrder().first!.id, front.id)
        XCTAssertEqual(c.goals(for: front.id).first!.reviewState, "pending")
        XCTAssertEqual(c.goals(for: coordinator.id).first!.reviewState, "unknown")
    }
    /// #406: a lost dispatch counts as not delivered and goes again once the lead can take it.
    @MainActor func testALostDispatchGoesAgain() async throws {
        let (c, root, _, goal, _, coordinator) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision)
        let failed = try WebSocketFixture(dropTurns: true)
        try await c.client.connect(endpoint: failed.endpoint, token: "fixture")
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        XCTAssertEqual(c.state.goals![0].reviewEvents!.first!.delivery, "pending"); XCTAssertEqual(c.state.goals![0].reviewEvents!.first!.uncertainSends, 1)
        XCTAssertEqual(c.state.receipts.count, 1)
        let recovered = try WebSocketFixture()
        try await c.client.connect(endpoint: recovered.endpoint, token: "fixture")
        c.state.sessions[2].activity = "Idle"; c.state.sessions[2].activeTurn = nil; c.updateRetry = [:]
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.map(\.state), ["Outcome unknown", "Accepted"])
        XCTAssertTrue(c.state.receipts[1].detail.hasPrefix(Coordinator.resendNote))
        withExtendedLifetime((failed, recovered)) {}
    }
    @MainActor func testCoordinatorApprovalIsVisibleOnGoalAndUnknownCandidateIsNotDuplicated() async throws {
        let (c, root, _, goal, _, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.sessions[2].threadID = ""; c.state.sessions[2].activity = "Unknown"
        do { _ = try await c.delegateGoal(goal.id, expectedRevision: goal.revision); XCTFail("Must reconcile setup") } catch {}
        XCTAssertEqual(c.state.sessions.count, 3)
        c.state.sessions[2] = coordinator
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision)
        c.state.goals?[0].humanActions = []
        c.attention = [Attention(id: "approval", wireID: 1, method: "approval", params: [:], sessionID: coordinator.id, generation: 0)]
        XCTAssertTrue(c.needsHumanAction(c.state.goals![0]))
        XCTAssertEqual(c.goalAttentionKind(c.state.goals![0]), .inputRequested)
    }

    @MainActor func testLegacyManagerSendCannotCreateSecondGoalForDedicatedCoordinator() async throws {
        let (c, root, front, goal, _, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: goal.revision)
        do { try await c.send(coordinator.id, text: "Continue", caller: "manager:" + front.id, expectedRevision: 0); XCTFail("Use goal-message routing") } catch {
            XCTAssertTrue(error.localizedDescription.contains("ymux_message_goal"))
        }
        XCTAssertEqual(c.state.goals!.count, 1); XCTAssertNil(c.state.sessions[2].goalID); XCTAssertTrue(c.state.receipts.isEmpty)
    }


    /// A lead reads its goal, the user replies in the discussion, and the lead
    /// reads that reply from its inbox. The inbox gives the revision the reply
    /// produced, so the lead's update succeeds without another goal read (#136).
    @MainActor func testInboxGivesCurrentRevisionAfterUserMessage() throws {
        let (c, root, _, goal, _, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: c.state.goals![0].revision)
        try c.acknowledgeInbox(coordinator.id, ids: c.state.supervisorUpdates?.map(\.id) ?? [])
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision])
        let read = c.state.goals![0].revision
        try c.sendGoalMessage(goal.id, text: "Carry on")

        // The revision from before the reply is still stale, and the error says what changed.
        XCTAssertThrowsError(try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": read])) { error in
            XCTAssertTrue(error.localizedDescription.contains("(\(read + 1))"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("User message addressed directly to this goal"), error.localizedDescription)
        }

        let inbox = c.inboxResult(coordinator.id)
        let message = try XCTUnwrap((inbox["messages"] as? [Object])?.first)
        let goals = try XCTUnwrap(inbox["goals"] as? [Object])
        XCTAssertEqual(goals.count, 1)
        XCTAssertEqual(goals[0]["goal_id"] as? String, goal.id)
        XCTAssertEqual(goals[0]["revision"] as? Int, c.state.goals![0].revision)
        XCTAssertEqual(goals[0]["unconsumed_review_events"] as? [String], ["User message addressed directly to this goal"])

        try c.acknowledgeInbox(coordinator.id, ids: [string(message["id"])])
        XCTAssertNoThrow(try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": goals[0]["revision"] as! Int, "work_state": "human", "human_actions": ["Review"]]))
        XCTAssertEqual(c.state.goals![0].reviewEvents?.allSatisfy { $0.delivery == "consumed" }, true)

        // With nothing new for the goal, the inbox adds no goals entry.
        XCTAssertNil(c.inboxResult(coordinator.id)["goals"])
    }

    /// Agent posts the user hasn't read mark the goal in the sidebar until its discussion is shown (#200).
    @MainActor func testUnseenAgentPostsMarkGoalUntilShown() throws {
        var c: Coordinator!, root: URL, goal: Goal, coordinator: Session
        do { let f = try fixture(); (c, root, goal, coordinator) = (f.0, f.1, f.3, f.5) }
        defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: c.state.goals![0].revision)
        func unseen() -> Bool { c.projection.applyIfStale(); return c.projection.goals[goal.id]?.unseenUpdate == true }
        func restart() throws { c.flushSaves(); c = nil; c = try Coordinator(directory: root) }
        func post(_ text: String) throws { _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "ledger_message": text]) }
        XCTAssertFalse(unseen())

        // A goal update that posts nothing, and the user's own reply, aren't updates.
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision])
        try c.sendGoalMessage(goal.id, text: "Carry on")
        XCTAssertFalse(unseen())
        try c.acknowledgeInbox(coordinator.id, ids: (c.inboxResult(coordinator.id)["messages"] as? [Object] ?? []).map { string($0["id"]) })

        try post("First result")
        let first = try XCTUnwrap(c.state.goals![0].ledgerEntries?.last)
        XCTAssertEqual(c.state.goals![0].unseenUpdateAt, first.createdAt)
        XCTAssertTrue(unseen())
        try post("Second result")
        XCTAssertEqual(c.state.goals![0].unseenUpdateAt, first.createdAt, "it keeps the oldest unseen post")

        // Showing the goal marks it seen without changing what agents see of it.
        let revision = c.state.goals![0].revision
        c.ui.viewedGoalID = goal.id
        XCTAssertFalse(unseen())
        XCTAssertEqual(c.state.goals![0].revision, revision)

        // Posts arrive read while the goal is on screen, and unseen while another one is.
        try post("Seen live")
        XCTAssertFalse(unseen())
        c.ui.viewedGoalID = "another-goal"
        try post("Arrived while away")
        XCTAssertTrue(unseen())
        XCTAssertTrue(c.projection.matchesModel)

        // The mark is saved with the post, so it survives a restart; so is reading it.
        try restart()
        XCTAssertTrue(unseen())
        // Mark as Read clears it from the menu, without opening the goal.
        c.markGoalUpdatesSeen(goal.id)
        XCTAssertFalse(unseen())
        try restart()
        XCTAssertNil(c.state.goals?.first { $0.id == goal.id }?.unseenUpdateAt)

        // A star is saved too, without a new revision (#214).
        let starRevision = c.state.goals![0].revision
        c.setGoalStarred(goal.id, true)
        try restart()
        XCTAssertEqual(c.state.goals?.first { $0.id == goal.id }?.starred, true)
        XCTAssertEqual(c.state.goals![0].revision, starRevision)
        c.setGoalStarred(goal.id, false)
        try restart()
        XCTAssertNil(c.state.goals?.first { $0.id == goal.id }?.starred)
    }

    @MainActor func testAgentPostsReportOnceForNotification() throws {
        let (c, root, _, goal, _, coordinator) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try c.activateGoalCoordinator(goal.id, coordinatorID: coordinator.id, expectedRevision: c.state.goals![0].revision)
        var posted: [GoalNotification] = []
        _ = c.addAgentPostListener { goal, entry in if let note = GoalNotification(goal: goal, entry: entry) { posted.append(note) } }

        // A goal update without a message or new actions adds nothing to the discussion.
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision])
        XCTAssertTrue(posted.isEmpty)

        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "ledger_message": "## Done\n\nMerged **[the fix](https://example.com/pr/1)** in `main`."])
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted.last?.goalID, goal.id)
        XCTAssertEqual(posted.last?.title, c.state.goals![0].title)
        XCTAssertEqual(posted.last?.body, "Received an update")
        XCTAssertEqual(posted.last?.entryID, c.state.goals![0].ledgerEntries?.last?.id)

        // The user's own reply is not an agent post.
        try c.sendGoalMessage(goal.id, text: "Carry on")
        XCTAssertEqual(posted.count, 1)

        let read = c.inboxResult(coordinator.id)
        try c.acknowledgeInbox(coordinator.id, ids: (read["messages"] as? [Object] ?? []).map { string($0["id"]) })
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "human", "human_actions": ["Review the PR"]])
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted.last?.body, GoalNotification.needsYou)

        // A later message that keeps the same action asks nothing new.
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "human", "human_actions": ["Review the PR"], "ledger_message": "Still waiting on the review."])
        XCTAssertEqual(posted.count, 3)
        XCTAssertEqual(posted.last?.body, GoalNotification.update)

        // A message that adds an action alongside the existing one does.
        _ = try c.updateGoal(managerID: coordinator.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "human", "human_actions": ["Review the PR", "Approve the deploy"], "ledger_message": "One more thing."])
        XCTAssertEqual(posted.count, 4)
        XCTAssertEqual(posted.last?.body, GoalNotification.needsYou)
    }

    func testRequestsOnlyNotificationFilter() {
        let goal = Goal(managerID: "m", title: "Ship it")
        let reply = GoalLedgerEntry(author: "Lead", authorID: "m", kind: "message", body: "Still waiting on the same review")
        let completion = GoalLedgerEntry(author: "Lead", authorID: "m", kind: "status", body: "Goal completed")
        let action = GoalLedgerEntry(author: "Lead", authorID: "m", kind: "message", body: "I need a review", actions: ["Review the PR"])
        let task = GoalLedgerEntry(author: "Lead", authorID: "m", kind: GoalNotification.localTaskKind, body: "Approve the task")
        let alert = GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: BackgroundProblem.entryKind, body: "Out of Background: the lead stopped")
        let human = GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Carry on")
        let status = GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: "Back in Background")
        var deletedAction = action
        deletedAction.deletedAt = Date()

        for background in [false, true] {
            for onlyRequests in [false, true] {
                func body(_ entry: GoalLedgerEntry) -> String? {
                    GoalNotification(goal: goal, entry: entry, background: background, onlyRequests: onlyRequests)?.body
                }
                let ordinaryUpdate = background || onlyRequests ? nil : GoalNotification.update
                XCTAssertEqual(body(reply), ordinaryUpdate)
                XCTAssertEqual(body(completion), ordinaryUpdate)
                XCTAssertEqual(body(action), GoalNotification.needsYou)
                XCTAssertEqual(body(task), GoalNotification.localTask)
                XCTAssertEqual(body(alert), alert.body)
                XCTAssertNil(body(human))
                XCTAssertNil(body(status))
                XCTAssertNil(body(deletedAction))
            }
        }
        XCTAssertTrue(GoalNotification.notifies(reply, background: false), "ordinary updates still mark the goal unread")
    }

    @MainActor func testRequestsOnlyNotificationSettingSurvivesRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-notification-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var c: Coordinator! = try Coordinator(directory: root)
        try c.persist()
        c = nil

        c = try Coordinator(directory: root)
        XCTAssertNil(c.state.settings.notifyOnlyRequests, "saved settings before this option have no value")
        XCTAssertFalse(c.state.settings.notifiesOnlyRequests)
        XCTAssertTrue(c.state.settings.notifiesAgentPosts)

        c.state.settings.notifyOnlyRequests = true
        c.state.settings.notifyAgentPosts = false
        c.saveUI()
        c.flushSaves()
        c = nil

        let reopened = try Coordinator(directory: root)
        XCTAssertTrue(reopened.state.settings.notifiesOnlyRequests)
        XCTAssertFalse(reopened.state.settings.notifiesAgentPosts, "the master setting is independent")
    }

    func testNotificationNamesOnlyTheGoal() {
        let goal = Goal(managerID: "m", title: "Ship it")
        let post = GoalLedgerEntry(author: "Lead", authorID: "m", kind: "message", body: "Merged the fix", actions: ["Review the PR"])
        let note = GoalNotification(goal: goal, entry: post)
        XCTAssertEqual(note?.title, "Ship it")
        XCTAssertEqual(note?.body, GoalNotification.needsYou)
        XCTAssertEqual(GoalNotification(goal: goal, entry: GoalLedgerEntry(author: "Lead", authorID: "m", kind: "message", body: "Merged the fix"))?.body, GoalNotification.update)
        XCTAssertNil(GoalNotification(goal: goal, entry: GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Hi")))
        XCTAssertNil(GoalNotification(goal: goal, entry: GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: "Projects changed")))
    }
}
