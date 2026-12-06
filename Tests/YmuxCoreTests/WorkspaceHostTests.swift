import XCTest
#if canImport(Combine)
import Combine
#endif
@testable import YmuxCore

/// Pages act through `any WorkspaceHost`; for the in-process coordinator that must behave
/// exactly as calling it directly (docs/architecture.md, "Workspace host").
final class WorkspaceHostTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Goal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-" + UUID().uuidString)
        let project = root.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let manager = Session(projectID: project.path, title: "Manager", workspace: project.path, manager: true, readOnly: true)
        c.state.sessions = [manager]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Launch", "human_actions": ["Approve", "Choose date"]])
        return (c, root, goal)
    }

    @MainActor func testAReplyThroughTheProtocolLandsAndClearsItsDraftInTheSameTick() throws {
        let (c, root, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let host: any WorkspaceHost = c
        host.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "Ship it", action: "Approve"))
        let before = host.view.state.goals?.first?.ledgerEntries?.count ?? 0
        // As the composer does: post, then clear the draft, with no suspension between.
        try host.postGoalLedgerReply(goal.id, text: "Ship it", action: "Approve")
        host.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft())
        XCTAssertEqual(host.view.state.goals?.first?.ledgerEntries?.count, before + 1, "the reply is in the view at once")
        XCTAssertEqual(host.view.goalLedger(goal.id).last?.body, "Ship it")
        XCTAssertEqual(host.goalLedgerDraft(goal.id).text, "")
    }

    @MainActor func testDefaultedActionsBehaveAsTheCoordinatorsOwn() throws {
        let (c, root, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let host: any WorkspaceHost = c
        // completeHumanAction(_:action:) and setGoalStatus(_:status:) rely on the coordinator's defaults.
        try host.completeHumanAction(goal.id, action: "Approve")
        XCTAssertEqual(host.view.state.goals?.first?.humanActions, ["Choose date"])
        try host.setGoalStatus(goal.id, status: "done")
        XCTAssertEqual(host.view.state.goals?.first?.status, "done")
        try host.setGoalStatus(goal.id, status: "active")
        XCTAssertEqual(c.state.goals?.first?.status, "active", "the same coordinator state")
    }

    @MainActor func testTheProjectionAndRedrawsFollowTheHostsChanges() throws {
        let (c, root, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let host: any WorkspaceHost = c
        var fired = 0
        let subscription = host.changes.sink { _ in fired += 1 }
        defer { subscription.cancel() }
        host.projection.applyIfStale()
        XCTAssertEqual(host.projection.goals[goal.id]?.status, "active")
        try host.setGoalStatus(goal.id, status: "done")
        XCTAssertGreaterThan(fired, 0)
        host.projection.applyIfStale()
        XCTAssertEqual(host.projection.goals[goal.id]?.status, "done")
        XCTAssertTrue(host.projection.matchesModel)
    }
}
