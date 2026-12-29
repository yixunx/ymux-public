import XCTest
@testable import YmuxCore

final class GoalOwnershipTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Project, Project) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ownership-" + UUID().uuidString)
        let a = root.appendingPathComponent("projects/alpha"), b = root.appendingPathComponent("projects/beta")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        return (c, root, c.projects.first { $0.path == a.path }!, c.projects.first { $0.path == b.path }!)
    }
    @MainActor func testManualGoalWithoutManagerPersistsProjectsDiscussionAndHumanWait() async throws {
        let (c, root, a, b) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Ship", detail: "Exact user intent", projectIDs: [a.id, b.id], workState: .human, humanAction: "Choose a date")
        await Task.yield()
        XCTAssertTrue(c.state.sessions.isEmpty); XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertEqual(c.goalWorkState(goal), .human); XCTAssertEqual(c.goalLedger(goal.id).first?.body, "Exact user intent")
        XCTAssertEqual(c.goalProjectIDs(goal), [a.id, b.id])
        XCTAssertThrowsError(try c.createGoal(title: "Bad", detail: "", projectIDs: [a.id, a.id]))
        XCTAssertThrowsError(try c.createGoal(title: "Bad", detail: "", projectIDs: [a.id], workState: .human))
        try c.postGoalLedgerReply(goal.id, text: "Use Friday", action: "Choose a date")
        XCTAssertEqual(c.goalWorkState(c.state.goals![0]), .agent)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.goalID, goal.id)
        XCTAssertTrue(c.state.goals![0].humanActions.isEmpty)
        XCTAssertEqual(c.goalLedger(goal.id).last?.body, "Use Friday")
        let restored = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
        XCTAssertEqual(restored.goals![0].id, goal.id)
        XCTAssertEqual(restored.goals![0].projectIDs, [a.id, b.id])
        XCTAssertEqual(restored.supervisorUpdates?.first?.id, c.state.supervisorUpdates?.first?.id)
    }
    @MainActor func testProvisioningIsIdempotentAndDoesNotDispatchFrontManager() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var front = Session(projectID: a.id, title: "Goal manager", workspace: a.path, manager: true, readOnly: true)
        front.threadID = "front"; front.activity = "Running"; front.activeTurn = "unrelated"
        c.state.sessions = [front]
        let goal = try c.createGoal(title: "Independent", detail: "Do the task", projectIDs: [a.id])
        // Let disconnected initial scheduling finish before connecting the private fixture.
        for _ in 0..<5 { await Task.yield() }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        async let first: Void = c.ensureGoalOwner(goal.id)
        async let second: Void = c.ensureGoalOwner(goal.id)
        _ = try await (first, second)
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(c.state.sessions.count, 2); XCTAssertEqual(owner.projectID, a.id)
        XCTAssertEqual(c.topManager?.id, front.id); XCTAssertEqual(c.state.sessions[0].activeTurn, "unrelated")
        try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.count, 1); XCTAssertEqual(c.state.receipts[0].sessionID, owner.id)
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.state.sessions.count, 2); XCTAssertEqual(c.state.sessions[0].revision, front.revision)
    }
    @MainActor func testDiscussionAndActionRepliesTargetExistingOwnerWithIdleWorkerAndFront() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var front = Session(projectID: a.id, title: "Front", workspace: a.path, manager: true)
        front.threadID = "front"; c.state.sessions = [front]
        let goal = try c.createGoal(title: "Owned task", detail: "", projectIDs: [a.id], workState: .human, humanAction: "Choose a color")
        for _ in 0..<5 { await Task.yield() }
        var owner = Session(projectID: a.id, title: "Owner", workspace: a.path, manager: true)
        owner.threadID = "owner"; owner.parentID = front.id
        owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        var worker = Session(projectID: a.id, title: "Existing worker", workspace: a.path)
        worker.threadID = "worker"; worker.parentID = owner.id; worker.goalID = goal.id
        c.state.sessions += [owner, worker]
        c.state.goals?[0].managerID = owner.id; c.state.goals?[0].coordinatorGeneration = 1
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try c.postGoalLedgerReply(goal.id, text: "Read the project note")
        for _ in 0..<50 {
            if c.state.receipts.contains(where: { $0.operation == "turn/start" && $0.state == "Accepted" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/start" }.map(\.sessionID), [owner.id])
        try await c.deliverGoalFeedback(goal.id)
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/steer" }.count, 0, "Feedback included in the review must not be steered again")
        // The reply is in the prompt, so its delivery acknowledged it (#149).
        XCTAssertTrue(c.state.supervisorUpdates?.isEmpty ?? true)
        XCTAssertTrue(c.state.receipts[0].detail.contains("Read the project note"))
        XCTAssertFalse(c.state.receipts[0].detail.contains("Goal-review instructions"), "Review triggers carry the reply, not the role policy")
        try c.postGoalLedgerReply(goal.id, text: "Use amber", action: "Choose a color")
        for _ in 0..<50 {
            if c.state.receipts.contains(where: { $0.operation == "turn/steer" && $0.state == "Accepted" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/steer" }.count, 1)
        let steer = try XCTUnwrap(c.state.receipts.first { $0.operation == "turn/steer" })
        XCTAssertTrue(steer.detail.contains("Use amber") && steer.detail.contains("request=\"Choose a color\"") && steer.detail.contains("while you're working"), steer.detail)
        XCTAssertTrue(c.state.supervisorUpdates?.filter(\.isHumanFeedback).isEmpty ?? true)
        XCTAssertTrue(c.state.receipts.allSatisfy { $0.sessionID == owner.id })
        XCTAssertEqual(c.state.sessions.count, 3)
        XCTAssertEqual(c.state.sessions[0].revision, front.revision)
        XCTAssertEqual(c.state.sessions[2].revision, worker.revision)
        XCTAssertEqual(c.state.sessions[1].threadID, owner.threadID)
        XCTAssertEqual(c.goalLedger(goal.id).suffix(2).map(\.body), ["Read the project note", "Use amber"])
        XCTAssertTrue(c.state.goals![0].humanActions.isEmpty)
    }

    /// #168: a pending worker report no longer turns the reply into a bare
    /// reconciliation trigger, idle or running; the prompt names the report.
    @MainActor func testReplyReachesTheLeadWithOtherWorkPending() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        var front = Session(projectID: a.id, title: "Front", workspace: a.path, manager: true)
        front.threadID = "front"; c.state.sessions = [front]
        let goal = try c.createGoal(title: "Owned task", detail: "", projectIDs: [a.id], workState: .human, humanAction: "Choose a color")
        for _ in 0..<5 { await Task.yield() }
        var owner = Session(projectID: a.id, title: "Owner", workspace: a.path, manager: true)
        owner.threadID = "owner"; owner.parentID = front.id
        owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1
        var worker = Session(projectID: a.id, title: "Build fixer", workspace: a.path)
        worker.threadID = "worker"; worker.parentID = owner.id; worker.goalID = goal.id
        c.state.sessions += [owner, worker]
        c.state.goals?[0].managerID = owner.id; c.state.goals?[0].coordinatorGeneration = 1
        var report = SupervisorUpdate(sourceID: worker.id, managerID: owner.id, kind: "Worker result", detail: "Tests pass")
        report.goalID = goal.id; c.state.supervisorUpdates = [report]
        // The lead has read the discussion, so the whole prompt fits in the receipt.
        c.noteLedgerSeen(sessionID: owner.id, goalID: goal.id, ids: c.goalLedger(goal.id).map(\.id))
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try c.postGoalLedgerReply(goal.id, text: "Read the project note")
        for _ in 0..<50 {
            if c.state.receipts.contains(where: { $0.operation == "turn/start" && $0.state == "Accepted" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let start = try XCTUnwrap(c.state.receipts.first { $0.operation == "turn/start" })
        XCTAssertTrue(start.detail.contains("<user_reply") && start.detail.contains("Read the project note"), start.detail)
        XCTAssertTrue(start.detail.contains("Also waiting for you: 1 unacknowledged inbox message (from Build fixer)"), start.detail)
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.id), [report.id], "Only the reply is acknowledged by delivery")
        try c.postGoalLedgerReply(goal.id, text: "Use amber", action: "Choose a color")
        for _ in 0..<50 {
            if c.state.receipts.contains(where: { $0.operation == "turn/steer" && $0.state == "Accepted" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let steer = try XCTUnwrap(c.state.receipts.first { $0.operation == "turn/steer" })
        XCTAssertTrue(steer.detail.contains("Use amber") && steer.detail.contains("while you're working") && steer.detail.contains("(from Build fixer)"), steer.detail)
    }

    @MainActor func testReviewCapturesOnlyExistingFeedbackAndKeepsWhatALostSendCarried() async throws {
        for lost in [false, true] {
            let (c, root, a, _) = try fixture()
            defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
            var owner = Session(projectID: a.id, title: "Owner", workspace: a.path, manager: true)
            owner.threadID = "owner"; owner.activity = "Idle"; owner.coordinatorGeneration = 1
            var goal = Goal(managerID: owner.id, title: "Feedback")
            goal.automaticOwner = true; goal.projectIDs = [a.id]; goal.coordinatorGeneration = 1; goal.workState = "agent"
            owner.coordinatorGoalID = goal.id
            c.state.sessions = [owner]; c.state.goals = [goal]
            // Seed while disconnected, so the scheduled task cannot dispatch.
            try c.sendGoalMessage(goal.id, text: "First reply")
            for _ in 0..<5 { await Task.yield() }
            let firstID = c.state.supervisorUpdates![0].id
            let peer = try WebSocketFixture(dropTurns: lost, delayTurns: !lost)
            defer { withExtendedLifetime(peer) {} }
            try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
            let dispatch = Task { try await c.deliverGoalReviews() }
            if !lost {
                for _ in 0..<100 {
                    if c.state.goals![0].reviewState == "sending" { break }
                    try await Task.sleep(for: .milliseconds(1))
                }
                try c.sendGoalMessage(goal.id, text: "Later reply")
            }
            try await dispatch.value
            // A lost send keeps the message unread, to go again (#406); an accepted one delivered it in the prompt.
            XCTAssertEqual(c.state.supervisorUpdates?.first(where: { $0.id == firstID })?.delivery, lost ? "pending" : nil)
            if lost {
                XCTAssertEqual(c.state.goals![0].reviewState, "pending")
                let restored = try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite"))
                XCTAssertEqual(restored.supervisorUpdates?.first?.delivery, "pending")
                try await c.deliverGoalReviews()
                XCTAssertEqual(c.state.receipts.count, 1, "not until its owner is known to be idle again")
            } else {
                XCTAssertEqual(c.state.supervisorUpdates?.last?.delivery, "pending")
                try await c.deliverGoalFeedback(goal.id)
                XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start", "turn/steer"])
                XCTAssertTrue(c.state.receipts[0].detail.contains("First reply") && !c.state.receipts[0].detail.contains("Later reply"), "The review carries only feedback that existed when it was sent")
                XCTAssertTrue(c.state.receipts[1].detail.contains("Later reply"))
                XCTAssertEqual(c.state.supervisorUpdates?.count, 0, "Feedback delivered in the prompt is acknowledged")
                try await c.deliverGoalFeedback(goal.id)
                XCTAssertEqual(c.state.receipts.count, 2)
            }
        }
    }

    @MainActor func testUnconfirmedOwnerCreationIsNotRepeated() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Lost setup", detail: "", projectIDs: [a.id])
        for _ in 0..<5 { await Task.yield() }
        let lost = try WebSocketFixture(dropStarts: true)
        try await c.client.connect(endpoint: lost.endpoint, token: "fixture")
        do { try await c.ensureGoalOwner(goal.id); XCTFail("Must retain uncertain setup") } catch {}
        XCTAssertEqual(c.state.sessions.count, 1); XCTAssertTrue(c.state.sessions[0].threadID.isEmpty)
        let peer = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        do { try await c.ensureGoalOwner(goal.id); XCTFail("Must not create a duplicate") } catch {}
        XCTAssertEqual(c.state.sessions.count, 1); XCTAssertTrue(c.state.receipts.isEmpty)
        withExtendedLifetime((lost, peer)) {}
    }
    @MainActor func testBusyFeedbackSteersOnceAndRetainsInboxUntilAcknowledged() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Steer", detail: "", projectIDs: [a.id])
        for _ in 0..<5 { await Task.yield() }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goal.id)
        c.state.goals?[0].reviewState = "none"
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "original-turn"
        try c.sendGoalMessage(goal.id, text: "Change the result to 28")
        for _ in 0..<50 {
            if c.state.receipts.contains(where: { $0.operation == "turn/steer" && $0.state == "Accepted" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(c.state.receipts.filter { $0.operation == "turn/steer" }.count, 1)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "original-turn")
        XCTAssertTrue(c.state.receipts[0].detail.contains("Change the result to 28"), "The steer carries the feedback itself")
        XCTAssertTrue(c.state.supervisorUpdates?.isEmpty ?? true)
        try await c.deliverGoalFeedback(goal.id)
        XCTAssertEqual(c.state.receipts.count, 1)
        XCTAssertEqual(c.goalLedger(goal.id).last?.body, "Change the result to 28")
    }
    @MainActor func testHumanWaitNeedsNoOwnerExternalCheckCreatesOneWhenDueAndPauseHolds() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Wait", detail: "", projectIDs: [a.id], workState: .human, humanAction: "Choose")
        for _ in 0..<5 { await Task.yield() }
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goal.id); XCTAssertTrue(c.state.sessions.isEmpty)
        c.state.goals?[0].humanActions = []; c.state.goals?[0].workState = "external"
        c.state.goals?[0].checks = [GoalCheck(condition: "Build", method: "Read CI", nextCheck: Date().addingTimeInterval(60))]
        try await c.ensureGoalOwner(goal.id); XCTAssertTrue(c.state.sessions.isEmpty)
        try c.setGoalStatus(goal.id, status: "snoozed", until: Date().addingTimeInterval(300))
        c.state.goals?[0].checks[0].nextCheck = .distantPast
        try await c.ensureGoalOwner(goal.id); XCTAssertTrue(c.state.sessions.isEmpty)
        try c.setGoalStatus(goal.id, status: "active")
        try c.reconcileGoals(); try await c.ensureGoalOwner(goal.id)
        for _ in 0..<30 { if c.goalOwner(c.state.goals![0]) != nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(c.goalOwner(c.state.goals![0])); XCTAssertEqual(c.state.sessions.count, 1)
        XCTAssertNotNil(c.state.goals?[0].checks[0].requestedAt)
    }
    @MainActor func testExplicitReviewActivatesHumanWaitingGoalButADueCheckOnlyWakesTheLead() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Human review", detail: "", projectIDs: [a.id], workState: .human, humanAction: "Choose")
        for _ in 0..<5 { await Task.yield() }
        c.state.goals?[0].checks = [GoalCheck(condition: "Old condition", method: "Read fixture", nextCheck: .distantPast)]
        try c.reconcileGoals()
        XCTAssertNotNil(c.state.goals?[0].checks[0].requestedAt)
        XCTAssertEqual(c.state.goals?[0].reviewState, "pending")
        XCTAssertEqual(c.goalWorkState(c.state.goals![0]), .human, "The request to the user stands until the lead changes it")
        try c.requestGoalReview(goal.id)
        XCTAssertEqual(c.goalWorkState(c.state.goals![0]), .agent)
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goal.id)
        for _ in 0..<30 { if c.goalOwner(c.state.goals![0]) != nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(c.state.sessions.count, 1)
    }
    @MainActor func testGoalCanvasExcludesOtherGoalsAndFrontButIncludesDescendants() throws {
        let (c, root, a, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var front = Session(projectID: a.id, title: "Front", workspace: a.path, manager: true)
        front.threadID = "front"; c.state.sessions = [front]
        let one = try c.createGoal(title: "One", detail: "", projectIDs: [a.id])
        let two = try c.createGoal(title: "Two", detail: "", projectIDs: [a.id])
        var owner = Session(projectID: a.id, title: "Owner", workspace: a.path, manager: true)
        owner.coordinatorGoalID = one.id; owner.coordinatorGeneration = 1; owner.parentID = front.id
        c.state.sessions.append(owner); c.state.goals?[0].managerID = owner.id; c.state.goals?[0].coordinatorGeneration = 1
        var worker = Session(projectID: a.id, title: "Worker", workspace: a.path); worker.goalID = one.id; worker.parentID = owner.id
        var other = Session(projectID: a.id, title: "Other", workspace: a.path); other.goalID = two.id
        c.state.sessions += [worker, other]
        XCTAssertEqual(Set(c.goalCanvasSessions(one.id).map(\.id)), [owner.id, worker.id])
        c.state.sessions[2].archived = true
        XCTAssertEqual(c.goalCanvasSessions(one.id).map(\.id), [owner.id])
        XCTAssertEqual(c.goalCanvasSessions(one.id, includeArchived: true).count, 2)
        XCTAssertEqual(c.visibleGoals(for: front.id).count, 2)
        XCTAssertThrowsError(try c.updateGoal(managerID: front.id, args: ["goal_id": one.id, "expected_revision": c.state.goals![0].revision]))
    }
    @MainActor func testGoalCanvasSessionsPlacesReplacedLeadFirst() throws {
        let (c, root, a, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var parent = try c.createGoal(title: "Parent", detail: "", projectIDs: [a.id])
        var child = try c.createGoal(title: "Child", detail: "", projectIDs: [a.id])
        child.parentGoalID = parent.id
        var oldLead = Session(projectID: a.id, title: "Old lead", workspace: a.path, manager: true)
        oldLead.coordinatorGoalID = parent.id; oldLead.coordinatorGeneration = 1; oldLead.archived = true
        var workerOne = Session(projectID: a.id, title: "Worker 1", workspace: a.path)
        workerOne.goalID = parent.id
        var childLead = Session(projectID: a.id, title: "Child lead", workspace: a.path, manager: true)
        childLead.coordinatorGoalID = child.id; childLead.coordinatorGeneration = 1
        var newLead = Session(projectID: a.id, title: "New lead", workspace: a.path, manager: true)
        newLead.coordinatorGoalID = parent.id; newLead.coordinatorGeneration = 2
        var workerTwo = Session(projectID: a.id, title: "Worker 2", workspace: a.path)
        workerTwo.goalID = parent.id; workerTwo.parentID = newLead.id
        workerOne.parentID = newLead.id

        parent.managerID = newLead.id; parent.coordinatorGeneration = 2
        child.managerID = childLead.id; child.coordinatorGeneration = 1
        c.state.goals = [parent, child]
        // Replaced lead sits after an existing worker and subgoal lead in state.sessions.
        c.state.sessions = [oldLead, workerOne, childLead, newLead, workerTwo]

        XCTAssertEqual(c.goalCanvasSessions(parent.id).map(\.id), [newLead.id, workerOne.id, childLead.id, workerTwo.id])
        XCTAssertEqual(c.goalCanvasSessions(child.id).map(\.id), [childLead.id])
    }
    /// #406: steering whose outcome is unknown, or a send under way at a crash, counts as not
    /// delivered: the feedback goes again, saying it may repeat.
    @MainActor func testLostSteeringAndCrashRecoveryGoAgain() async throws {
        let (c, root, a, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Steering loss", detail: "", projectIDs: [a.id])
        for _ in 0..<5 { await Task.yield() }
        let lost = try WebSocketFixture(threadLifecycle: true, dropSteers: true)
        try await c.client.connect(endpoint: lost.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goal.id)
        c.state.goals?[0].reviewState = "none"
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "busy"
        try c.sendGoalMessage(goal.id, text: "Keep this exact feedback")
        for _ in 0..<50 { if c.state.supervisorUpdates?.first?.uncertainSends == 1 { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(c.state.goals?[0].reviewState, "pending")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending")
        XCTAssertEqual(c.state.receipts.count, 1)
        let peer = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        c.updateRetry = [:]
        try await c.deliverGoalFeedback(goal.id); try await c.deliverGoalReviews()
        XCTAssertEqual(c.state.receipts.count, 2)
        XCTAssertTrue(c.state.receipts[1].detail.hasPrefix(Coordinator.resendNote), c.state.receipts[1].detail)
        c.state.goals?[0].reviewState = "sending"; c.recoverUncertainDeliveries()
        XCTAssertEqual(c.state.goals?[0].reviewState, "pending")
        XCTAssertEqual(c.goalLedger(goal.id).last?.body, "Keep this exact feedback")
        withExtendedLifetime((lost, peer)) {}
    }


}
