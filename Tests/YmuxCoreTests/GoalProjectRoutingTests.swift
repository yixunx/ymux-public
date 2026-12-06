import XCTest
@testable import YmuxCore

final class GoalProjectRoutingTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Project, Project, Project) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-routing-" + UUID().uuidString)
        for name in ["meta", "alpha", "beta"] { try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/" + name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        return (c, root, c.projects.first { $0.name == "meta" }!, c.projects.first { $0.name == "alpha" }!, c.projects.first { $0.name == "beta" }!)
    }
    @MainActor private func settleScheduling() async { for _ in 0..<10 { await Task.yield() } }
    @MainActor func testProjectlessGoalRoutesThenReplacesOwnerPreservingHistoryAndFeedback() async throws {
        let (c, root, meta, alpha, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Route me", detail: "Retain the user's original request", projectIDs: [])
        await settleScheduling()
        XCTAssertEqual(c.goalProjectIDs(goal), [])
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        try await c.ensureGoalOwner(goal.id)
        let router = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(router.projectID, meta.id)
        XCTAssertEqual(c.goalProjectIDs(c.state.goals![0]), [])
        let assigned = try c.updateGoal(managerID: router.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "project_ids": [alpha.id], "ledger_message": "Use Alpha; carry this decision forward"])
        XCTAssertEqual(assigned.projectIDs, [alpha.id])
        try await c.ensureGoalOwner(goal.id)
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, router.id); XCTAssertEqual(owner.projectID, alpha.id); XCTAssertEqual(owner.workspace, alpha.path)
        XCTAssertTrue(c.state.sessions.first { $0.id == router.id }!.archived)
        XCTAssertEqual(c.state.sessions.first { $0.id == router.id }!.threadID, router.threadID)
        XCTAssertEqual(c.state.goals![0].id, goal.id)
        XCTAssertTrue(c.goalLedger(goal.id).contains { $0.body == "Use Alpha; carry this decision forward" })
        XCTAssertEqual(c.goalLedger(goal.id).first?.body, goal.detail)
        XCTAssertThrowsError(try c.validateCoordinatorTool(router, name: "ymux_update_goal", args: ["goal_id": goal.id]))
    }
    @MainActor func testPrimaryProjectChangeReplacesIdleOwnerAndRetainsPermissionsAndReports() async throws {
        let (c, root, _, alpha, beta) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Move", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let old = try XCTUnwrap(c.goalOwner(c.state.goals![0])); c.state.sessions[0].readOnly = true
        var worker = Session(projectID: alpha.id, title: "Existing work", workspace: alpha.path)
        worker.threadID = "worker"; worker.goalID = goal.id; worker.parentID = old.id; c.state.sessions.append(worker)
        var feedback = SupervisorUpdate(sourceID: "human", managerID: old.id, kind: "Goal message", detail: "Keep my feedback")
        feedback.goalID = goal.id; c.state.supervisorUpdates = [feedback]
        try c.setGoalProjects(goal.id, projectIDs: [beta.id, alpha.id], expectedRevision: c.state.goals![0].revision)
        try await c.ensureGoalOwner(goal.id)
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertNotEqual(owner.id, old.id); XCTAssertEqual(owner.projectID, beta.id); XCTAssertTrue(owner.readOnly)
        XCTAssertEqual(c.state.sessions.first { $0.id == worker.id }?.parentID, owner.id)
        XCTAssertEqual(c.state.sessions.first { $0.id == worker.id }?.threadID, worker.threadID)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.id, feedback.id); XCTAssertEqual(c.state.supervisorUpdates?.first?.managerID, owner.id)
        XCTAssertEqual(c.state.sessions.filter { $0.coordinatorGoalID == goal.id && !$0.archived }.count, 1)
    }

    @MainActor func testExplicitEmptyProjectsPersistWithoutLegacyWorkerInference() async throws {
        let (c, root, meta, alpha, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let front = Session(projectID: meta.id, title: "Front", workspace: meta.path, manager: true); c.state.sessions = [front]
        let goal = try c.updateGoal(managerID: front.id, args: ["title": "Unassigned"], automaticOwner: true)
        var worker = Session(projectID: alpha.id, title: "Old work", workspace: alpha.path); worker.goalID = goal.id; c.state.sessions.append(worker)
        XCTAssertEqual(goal.projectIDs, []); XCTAssertEqual(c.goalProjectIDs(goal), [])
        try c.persist()
        let saved = try StoreReadback.snapshot(c.directory.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.goals?.first?.projectIDs, [])
        c.ui.selectGoal(goal.id); XCTAssertNil(c.ui.selectedProjectPath)
        XCTAssertEqual(c.goalInfo(goal)["project_assignment_needed"] as? Bool, true)
    }
    @MainActor func testChangingAdditionalProjectsKeepsOwnerAndHumanWait() async throws {
        let (c, root, _, alpha, beta) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Stay", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let old = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        c.state.goals?[0].workState = "human"; c.state.goals?[0].humanActions = ["Choose a date"]; c.state.goals?[0].reviewState = "none"
        try c.setGoalProjects(goal.id, projectIDs: [alpha.id, beta.id], expectedRevision: c.state.goals![0].revision)
        try await c.ensureGoalOwner(goal.id); try await c.deliverGoalReviews()
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, old.id); XCTAssertEqual(c.state.sessions.count, 1)
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertEqual(c.state.goals![0].workState, "human")
        try c.setGoalProjects(goal.id, projectIDs: [beta.id, alpha.id], expectedRevision: c.state.goals![0].revision)
        try await c.ensureGoalOwner(goal.id); try await c.deliverGoalReviews()
        XCTAssertNotEqual(c.goalOwner(c.state.goals![0])?.id, old.id)
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.projectID, beta.id)
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertEqual(c.state.goals![0].humanActions, ["Choose a date"])
    }
    @MainActor func testRunningOwnerFinishesBeforeTransferAndLateFeedbackStaysQueued() async throws {
        let (c, root, _, alpha, beta) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Running", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let old = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        c.state.sessions[0].activity = "Running"; c.state.sessions[0].activeTurn = "old-turn"
        c.state.goals?[0].reviewState = "none"
        var event = GoalReviewEvent(reason: "Original review", generation: 1, observedRevision: 1); event.delivery = "delivered"; event.turnID = "old-turn"
        c.state.goals?[0].reviewEvents = [event]
        try c.setGoalProjects(goal.id, projectIDs: [beta.id], expectedRevision: c.state.goals![0].revision)
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.state.sessions.count, 1); XCTAssertNil(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(c.state.sessions[0].activeTurn, "old-turn")
        try c.postGoalLedgerReply(goal.id, text: "Retain this late feedback")
        try await c.deliverGoalFeedback(goal.id)
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertThrowsError(try c.validateCoordinatorTool(old, name: "ymux_start_worker", args: ["goal_id": goal.id]))
        XCTAssertThrowsError(try c.validateGoalSessionProject(old))
        c.recordCoordinatorResult(sessionID: old.id, turnID: "old-turn", output: "Original work finished")
        XCTAssertNotEqual(c.state.goals![0].reviewState, "unknown")
        c.state.sessions[0].activity = "Idle"; c.state.sessions[0].activeTurn = nil
        try await c.ensureGoalOwner(goal.id)
        let next = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(next.projectID, beta.id); XCTAssertNotEqual(next.id, old.id)
        XCTAssertEqual(c.state.goals![0].coordinatorResult, "Original work finished")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.managerID, next.id)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending")
    }
    @MainActor func testCompletedOwnerTurnConsumesItsUpdateWithoutGoalUpdateButEarlyEndStaysUnknown() async throws {
        let (c, root, _, alpha, _) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Rollout", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let owner = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        let index = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == owner.id })
        // The owner receives "worker finished", archives the worker and ends the
        // turn without a goal update; a newer worker finishes meanwhile.
        c.state.sessions[index].activity = "Running"; c.state.sessions[index].activeTurn = "t1"
        var delivered = GoalReviewEvent(reason: "Associated session finished", generation: 1, observedRevision: 1); delivered.delivery = "delivered"; delivered.turnID = "t1"
        let newer = GoalReviewEvent(reason: "Associated session finished", generation: 2, observedRevision: 2)
        c.state.goals?[0].reviewEvents = [delivered, newer]; c.state.goals?[0].reviewState = "pending"
        c.recordCompletion(sessionID: owner.id, turn: ["id": "t1", "status": "completed", "items": []])
        XCTAssertEqual(c.state.goals![0].reviewEvents?.map(\.delivery), ["consumed", "pending"])
        XCTAssertEqual(c.state.goals![0].reviewState, "pending")
        // A turn that ended early still received its update (#238).
        var early = GoalReviewEvent(reason: "Associated session finished", generation: 3, observedRevision: 3); early.delivery = "delivered"; early.turnID = "t2"
        c.state.goals?[0].reviewEvents?.append(early)
        c.recordCompletion(sessionID: owner.id, turn: ["id": "t2", "status": "interrupted", "items": []])
        XCTAssertEqual(c.state.goals![0].reviewEvents?.last?.delivery, "consumed")
    }
    @MainActor func testProjectEditDuringCreationDoesNotBindStaleCandidate() async throws {
        let (c, root, _, alpha, beta) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Race", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true, delayStarts: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        let setup = Task { try await c.ensureGoalOwner(goal.id) }
        for _ in 0..<100 { if !c.state.sessions.isEmpty { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(c.state.sessions.count, 1)
        try c.setGoalProjects(goal.id, projectIDs: [beta.id], expectedRevision: c.state.goals![0].revision)
        try await setup.value
        XCTAssertNil(c.goalOwner(c.state.goals![0])); XCTAssertTrue(c.state.receipts.isEmpty)
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.projectID, beta.id)
        XCTAssertEqual(c.state.sessions.filter { !$0.archived }.count, 1)
        XCTAssertTrue(c.state.sessions[0].archived); XCTAssertEqual(c.state.sessions[0].projectID, alpha.id)
        XCTAssertEqual(c.state.goals![0].coordinatorGeneration, 2)
    }
    @MainActor func testUnknownOwnerOrReviewNeverCreatesReplacementAndPauseDefers() async throws {
        let (c, root, _, alpha, beta) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Unknown", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        try c.setGoalProjects(goal.id, projectIDs: [beta.id], expectedRevision: c.state.goals![0].revision)
        c.state.sessions[0].activity = "Unknown"
        try await c.ensureGoalOwner(goal.id); XCTAssertEqual(c.state.sessions.count, 1)
        c.state.sessions[0].activity = "Idle"; c.state.goals?[0].reviewState = "sending"
        do { try await c.ensureGoalOwner(goal.id); XCTFail("A send under way must block") } catch {}
        XCTAssertEqual(c.state.sessions.count, 1)
        c.state.goals?[0].reviewState = "none"
        try c.setGoalStatus(goal.id, status: "snoozed", until: Date().addingTimeInterval(600))
        try await c.ensureGoalOwner(goal.id); XCTAssertEqual(c.state.sessions.count, 1)
        try c.setGoalStatus(goal.id, status: "active")
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(c.goalOwner(c.state.goals![0])?.projectID, beta.id)
    }
    @MainActor func testLostCandidateIsNotDuplicatedAfterProjectChange() async throws {
        let (c, root, _, alpha, beta) = try fixture(); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let goal = try c.createGoal(title: "Lost candidate", detail: "", projectIDs: [alpha.id]); await settleScheduling()
        let lost = try WebSocketFixture(dropStarts: true)
        try await c.client.connect(endpoint: lost.endpoint, token: "fixture")
        do { try await c.ensureGoalOwner(goal.id); XCTFail("Expected lost response") } catch {}
        try c.setGoalProjects(goal.id, projectIDs: [beta.id], expectedRevision: c.state.goals![0].revision)
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime((lost, peer)) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        do { try await c.ensureGoalOwner(goal.id); XCTFail("Must reconcile the lost candidate first") } catch {}
        XCTAssertEqual(c.state.sessions.count, 1); XCTAssertFalse(c.state.sessions[0].archived)
        XCTAssertNil(c.goalOwner(c.state.goals![0])); XCTAssertTrue(c.state.receipts.isEmpty)
    }
    /// A new install has no projects folder, and a chosen one can disappear. The goal
    /// says so in words the user can act on, and its lead starts once a folder is chosen.
    @MainActor func testGoalExplainsAMissingProjectsFolderAndRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-no-folder-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data")); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(c.state.settings.projectRoot, "", "no folder is assumed")
        c.discoverProjects()
        XCTAssertEqual(c.projectDiscoveryError, "Choose a folder for your projects. An empty folder works.")
        XCTAssertThrowsError(try c.createProject(name: "stray", goal: "")) { XCTAssertEqual($0.localizedDescription, c.projectDiscoveryError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: "stray"), "an empty setting isn't the current directory")

        let goal = try c.createGoal(title: "New area", detail: "", projectIDs: []); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        do { try await c.ensureGoalOwner(goal.id); XCTFail("Must not start without a folder") }
        catch { XCTAssertEqual(error.localizedDescription, "Choose a folder for your projects. An empty folder works.") }

        let missing = root.appendingPathComponent("gone").path
        c.state.settings.projectRoot = missing; c.discoverProjects()
        XCTAssertEqual(c.projectDiscoveryError, "Your projects folder doesn't exist: \(missing). Choose another folder.")

        let folder = root.appendingPathComponent("projects"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        c.state.settings.projectRoot = folder.path; c.discoverProjects()
        XCTAssertNil(c.projectDiscoveryError)
        try await c.ensureGoalOwner(goal.id)
        XCTAssertEqual(URL(fileURLWithPath: try XCTUnwrap(c.goalOwner(c.state.goals![0])).workspace).lastPathComponent, "0_meta")
    }
    /// Claude runs its own CLI: its lead starts with no Codex at all, and a goal that
    /// wants Codex says what's missing instead of silently having no lead.
    @MainActor func testClaudeLeadStartsWithoutCodexAndACodexGoalSaysWhatsMissing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-no-codex-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data")); defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude"); try Data("#!/bin/sh\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.state.settings.executable = "/nonexistent/codex"; c.state.settings.claudeExecutable = claude.path
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: "codex-model", name: "", efforts: ["low"], defaultEffort: "low", isDefault: true),
                                         ModelCapability(provider: .claude, model: "claude-model", name: "", efforts: ["low"], defaultEffort: "low", isDefault: false)]
        c.discoverProjects()
        do { try await c.connect(); XCTFail("No Codex to connect to") } catch { XCTAssertTrue(error.localizedDescription.contains("Codex isn't installed at /nonexistent/codex")) }
        XCTAssertEqual(c.connection, "Codex not installed"); XCTAssertFalse(c.busy)

        let wantsCodex = try c.createGoal(title: "Codex", detail: "", projectIDs: [], modelChoice: ModelChoice(provider: .codex, model: "codex-model", effort: "low"))
        await settleScheduling()
        XCTAssertNil(c.goalOwner(c.state.goals![0]))
        XCTAssertTrue(try XCTUnwrap(c.state.goals?.first { $0.id == wantsCodex.id }?.ownerSetupError).contains("Install it and run `codex login`"))
        XCTAssertTrue(try XCTUnwrap(c.attentionNote(c.state.goals![0])).contains("Couldn't start the lead agent: Codex isn't installed"))

        let wantsClaude = try c.createGoal(title: "Claude", detail: "", projectIDs: [], modelChoice: ModelChoice(provider: .claude, model: "claude-model", effort: "low"))
        await settleScheduling()
        let goal = try XCTUnwrap(c.state.goals?.first { $0.id == wantsClaude.id })
        XCTAssertEqual(try XCTUnwrap(c.goalOwner(goal)).provider, .claude); XCTAssertNil(goal.ownerSetupError)

        // A goal with no model of its own uses what's installed once Codex can't be the default.
        c.state.settings.modelCatalog = c.state.settings.modelCatalog?.filter { $0.provider == .claude }
        XCTAssertTrue(c.canStartNewWork)
        c.state.settings.claudeExecutable = "/nonexistent/claude"
        XCTAssertFalse(c.canStartNewWork)
        XCTAssertEqual(c.providerProblem(.claude), "Claude Code isn't installed at /nonexistent/claude. Install it, set its path in Settings → Advanced, or choose a Codex model.")
    }
    /// A Claude lead that hasn't connected has received nothing: the goal stays ready to
    /// send and says why, instead of "couldn't confirm the lead received its update".
    @MainActor func testAClaudeLeadThatHasNotConnectedGetsItsReviewLater() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-claude-wait-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data")); defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude"); try Data("#!/bin/sh\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.state.settings.claudeExecutable = claude.path
        c.state.settings.modelCatalog = [ModelCapability(provider: .claude, model: "claude-model", name: "", efforts: ["low"], defaultEffort: "low", isDefault: false)]
        c.fakeTerminals.onLaunch = { _ in throw YmuxError.message("Terminal not ready") }
        c.discoverProjects()
        let created = try c.createGoal(title: "Claude", detail: "", projectIDs: [], modelChoice: ModelChoice(provider: .claude, model: "claude-model", effort: "low"))
        await settleScheduling()
        for _ in 0..<100 where c.state.goals?.first(where: { $0.id == created.id })?.reviewState != "pending" || c.claudeStartProblems.isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        let goal = try XCTUnwrap(c.state.goals?.first { $0.id == created.id })
        let owner = try XCTUnwrap(c.goalOwner(goal))
        XCTAssertEqual(goal.reviewState, "pending")
        XCTAssertEqual(c.attentionNote(goal), "Terminal not ready")
        XCTAssertNil(c.goalAttentionKind(goal))
        c.claudeStartProblems[owner.id] = nil
        XCTAssertNil(c.attentionNote(goal))
    }
    /// A lead whose turn failed shows why on its goal, until a later turn gets through.
    @MainActor func testGoalExplainsItsLeadsFailedTurn() throws {
        let unauthorized = #"failed: {"additionalDetails":null,"codexErrorInfo":{"httpConnectionFailed":{"httpStatusCode":401}},"message":"unexpected status 401 Unauthorized: Missing bearer"}"#
        XCTAssertEqual(Coordinator.turnFailureNote(unauthorized, provider: .codex, retry: "press Resend update"), "Codex isn't logged in. Run `codex login` in a terminal, then press Resend update to continue.")
        XCTAssertEqual(Coordinator.turnFailureNote(#"failed: {"message":"usage limit reached."}"#, provider: .codex, retry: "reply in this discussion"), "The lead agent's last turn failed: usage limit reached. To retry, reply in this discussion.")
        XCTAssertEqual(Coordinator.turnFailureNote("failed", provider: .claude, retry: "reply in this discussion"), "The lead agent's last turn failed. To retry, reply in this discussion.")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-failed-turn-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/alpha"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data")); defer { try? FileManager.default.removeItem(at: root) }
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        let project = try XCTUnwrap(c.projects.first)
        var owner = Session(projectID: project.id, title: "Lead", workspace: project.path, manager: true)
        var goal = Goal(managerID: owner.id, title: "Work"); goal.automaticOwner = true; goal.workState = "agent"; goal.projectIDs = [project.id]; goal.coordinatorGeneration = 1
        owner.threadID = "t"; owner.activity = "Idle"; owner.coordinatorGoalID = goal.id; owner.coordinatorGeneration = 1; owner.lastOutcome = unauthorized
        c.state.sessions = [owner]; c.state.goals = [goal]
        XCTAssertEqual(c.attentionNote(goal), "Codex isn't logged in. Run `codex login` in a terminal, then reply in this discussion to continue.")
        goal.reviewState = "none"; c.state.goals = [goal]
        c.state.sessions[0].lastOutcome = "completed"
        XCTAssertNil(c.leadTurnFailure(goal))
        c.state.sessions[0].lastOutcome = unauthorized; goal.workState = "human"; goal.humanActions = ["Review"]
        XCTAssertNil(c.leadTurnFailure(goal), "not while it waits for the user")
    }
    @MainActor func testRoutingCreatesMetaWhenCatalogHasNoManagerHome() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-empty-routing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data")); defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        let goal = try c.createGoal(title: "New area", detail: "", projectIDs: []); await settleScheduling()
        let peer = try WebSocketFixture(threadLifecycle: true); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture"); try await c.ensureGoalOwner(goal.id)
        let router = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
        XCTAssertEqual(URL(fileURLWithPath: router.workspace).lastPathComponent, "0_meta")
        XCTAssertEqual(c.goalProjectIDs(c.state.goals![0]), [])
        XCTAssertNoThrow(try c.validateCoordinatorTool(router, name: "ymux_create_project", args: [:]))
        XCTAssertThrowsError(try c.validateCoordinatorTool(router, name: "ymux_start_worker", args: ["goal_id": goal.id]))
    }
}
