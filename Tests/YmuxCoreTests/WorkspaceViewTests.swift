import XCTest
@testable import YmuxCore

/// The coordinator's `view`: made once per change, never stale, and its state indexes
/// built once per state version (docs/architecture.md, "Workspace view").
final class WorkspaceViewTests: XCTestCase {
    @MainActor private func host() throws -> (Coordinator, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-view-" + UUID().uuidString)
        return (try Coordinator(directory: dir), dir)
    }

    @MainActor func testTheViewIsReusedUntilSomethingItShowsChanges() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: dir.path, manager: true)
        c.state.sessions = [lead]; c.state.goals = [Goal(managerID: lead.id, title: "Ship")]
        let first = c.view
        XCTAssertTrue(first.caches === c.view.caches, "no change, same view")
        let index = first.goalHierarchyIndex
        XCTAssertTrue(index === c.view.goalHierarchyIndex, "the index is built once")

        // Live status alone: a new view, the same state indexes.
        c.attention = [Attention(id: "a", wireID: 1, method: "item/commandExecution/requestApproval", params: [:], sessionID: lead.id, generation: 0)]
        XCTAssertEqual(c.view.attention.map(\.id), ["a"])
        XCTAssertTrue(c.view.goalHierarchyIndex === index, "attention doesn't rebuild the goal index")

        // A state change: new indexes that see it.
        c.state.goals?.append(Goal(managerID: lead.id, title: "Second"))
        XCTAssertFalse(c.view.goalHierarchyIndex === index)
        XCTAssertEqual(c.view.orderedGoals.map(\.title), ["Ship", "Second"])
    }

    /// An agent's status changes often: the next state version keeps the goal tree and the
    /// session index, and what it rebuilds sees the change.
    @MainActor func testAChangeToAgentsAloneKeepsTheGoalTree() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: dir.path, manager: true)
        var worker = Session(projectID: "/alpha", title: "Worker", workspace: dir.path)
        let goal = Goal(managerID: lead.id, title: "Ship")
        worker.goalID = goal.id
        c.state.sessions = [lead, worker]; c.state.goals = [goal]
        let tree = c.view.goalHierarchyIndex.tree
        XCTAssertEqual(c.view.session(worker.id)?.title, "Worker")

        c.state.sessions[1].activity = "Running"
        XCTAssertTrue(c.view.goalHierarchyIndex.tree === tree, "the goals didn't change")
        XCTAssertEqual(c.view.goalHierarchyIndex.workers[goal.id]?.map(\.activity), ["Running"], "the agents' part is the new one")
        XCTAssertEqual(c.view.session(worker.id)?.activity, "Running")

        c.state.sessions.removeFirst()
        XCTAssertEqual(c.view.session(worker.id)?.activity, "Running", "the session index follows a removal")
        XCTAssertNil(c.view.session(lead.id))

        c.state.goalOrder = [goal.id]
        XCTAssertFalse(c.view.goalHierarchyIndex.tree === tree, "a new order makes a new tree")
        let ordered = c.view.goalHierarchyIndex.tree
        c.state.goals![0].title = "Shipped"
        XCTAssertFalse(c.view.goalHierarchyIndex.tree === ordered)
        XCTAssertEqual(c.view.orderedGoals.map(\.title), ["Shipped"])
    }

    @MainActor func testEveryLiveFieldReachesTheView() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        _ = c.view
        c.projects = [Project(name: "Alpha", path: "/alpha", workspaces: [])]; XCTAssertEqual(c.view.projects.map(\.id), ["/alpha"])
        c.waitingSessionIDs = ["w"]; XCTAssertEqual(c.view.waitingSessionIDs, ["w"])
        c.claudeBackgroundTasks = ["s": ["build"]]; XCTAssertEqual(c.view.claudeBackgroundTasks, ["s": ["build"]])
        c.claudeStartingTurns = ["s"]; XCTAssertEqual(c.view.claudeStartingTurns, ["s"])
        c.claudeStartProblems = ["s": "trust"]; XCTAssertEqual(c.view.claudeStartProblems, ["s": "trust"])
        c.claudeReady = ["s"]; XCTAssertEqual(c.view.claudeReady, ["s"])
        c.restoringSessionIDs = ["r"]; XCTAssertEqual(c.view.restoringSessionIDs, ["r"])
        c.embeddedAttachments = ["e"]; XCTAssertEqual(c.view.embeddedAttachments, ["e"])
        c.connection = "Connecting"; XCTAssertEqual(c.view.connection, "Connecting")
        c.connectionDetail = "detail"; XCTAssertEqual(c.view.connectionDetail, "detail")
        c.busy = true; XCTAssertTrue(c.view.busy)
        c.updateRetry = ["lead": (3, Date(), "refused")]; XCTAssertEqual(c.view.updateRetry["lead"]?.reason, "refused")
        c.sendingReviewsTo = ["lead"]; XCTAssertEqual(c.view.sendingReviewsTo, ["lead"])
        c.state.settings.theme = "file-x"; XCTAssertEqual(c.view.state.settings.theme, "file-x")
        c.discoveringProjects = true; XCTAssertTrue(c.view.discoveringProjects)
        c.projectDiscoveryError = "unreadable"; XCTAssertEqual(c.view.projectDiscoveryError, "unreadable")
        c.ledgerExportErrors = ["g": "full"]; XCTAssertEqual(c.view.ledgerExportErrors, ["g": "full"])
        c.pullRequestPollsRunning = ["check"]; XCTAssertEqual(c.view.pullRequestPollsRunning, ["check"])
    }

    /// What can start: the view answers as the coordinator does.
    @MainActor func testCapabilitiesMatchTheCoordinator() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        let claude = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "low")
        c.state.settings.modelCatalog = [ModelCapability(provider: .claude, model: "claude-haiku-5-5", name: "Haiku", efforts: ["low"], defaultEffort: "low", isDefault: false)]
        c.state.settings.defaultModel = claude
        c.state.settings.claudeExecutable = "/bin/sh"   // an executable stands in for the CLI
        XCTAssertEqual(c.view.availableModelChoices, c.availableModelChoices)
        XCTAssertEqual(c.view.defaultModelChoice, claude)
        for provider in [AgentProvider.claude, .codex] { XCTAssertEqual(c.view.canStartWork(provider: provider), c.canStartWork(provider: provider)) }
        XCTAssertEqual(c.view.canStartNewWork, c.canStartNewWork)
        XCTAssertTrue(c.view.canStartWork(provider: .claude)); XCTAssertFalse(c.view.canStartWork(provider: .codex), "Codex isn't connected")
        c.state.settings.claudeExecutable = "/nonexistent/claude"
        XCTAssertFalse(c.view.canStartWork(provider: .claude), "a changed setting is checked at once, not after the cached second")
        c.state.settings.claudeExecutable = "/bin/sh"
        c.busy = true; XCTAssertFalse(c.view.canStartWork(provider: .claude))
    }
}
