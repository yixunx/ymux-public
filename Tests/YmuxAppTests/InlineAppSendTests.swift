import XCTest
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

/// #484: an app's confirmed Send in a goal's discussion on the Mac. When its block names a request
/// that's still open, the message answers that request; otherwise it's an ordinary reply, as before.
/// Either way the reply box keeps what the user was typing.
@MainActor final class InlineAppSendTests: XCTestCase {
    private var root: URL?
    override func tearDown() async throws { if let root { try? FileManager.default.removeItem(at: root) } }

    func testSendAnswersTheAppsOpenRequestAndOtherwiseReplies() async throws {
        let base = URL(fileURLWithPath: InlineAppFiles.realPath(FileManager.default.temporaryDirectory.path)!)
        let root = base.appendingPathComponent("ymux-app-send-" + UUID().uuidString)
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let owner = Session(projectID: root.path, title: "Owner", workspace: root.path, manager: true)
        c.state.sessions = [owner]
        let goal = try c.updateGoal(managerID: owner.id, args: ["title": "Archive candidates"])
        let file = root.appendingPathComponent("app.html")
        try Data("<!doctype html><p>Pick</p>".utf8).write(to: file)
        let pick = "Choose what to archive in the app above"
        _ = try c.updateGoal(managerID: owner.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals!.first { $0.id == goal.id }!.revision,
                                                          "ledger_message": "```ymux-app\n{\"path\":\"\(file.path)\",\"action\":0}\n```\n\n```ymux-app\n{\"path\":\"\(file.path)\"}\n```",
                                                          "human_actions": [pick, "Review the PR"], "work_state": "human"])
        let page = try XCTUnwrap(InlineAppPage.goal(c, goalID: goal.id, entries: c.goalLedger(goal.id)))
        let apps = page.apps.values.sorted { $0.ref.index < $1.ref.index }
        XCTAssertEqual(apps.map(\.block.request), [pick, nil])
        c.stageGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "half-typed"))

        try await page.send("Archive: old", apps[0].block)
        var saved = c.state.goals!.first { $0.id == goal.id }!
        XCTAssertEqual(saved.humanActions, ["Review the PR"])
        XCTAssertEqual(c.goalLedger(goal.id).last?.quotedAction, pick)
        XCTAssertEqual(c.goalLedgerDraft(goal.id).text, "half-typed")

        // The request is answered: the same app's next Send, and an app without a request, are ordinary replies.
        try await page.send("Archive: older", apps[0].block)
        try await page.send("From the other app", apps[1].block)
        saved = c.state.goals!.first { $0.id == goal.id }!
        XCTAssertEqual(saved.humanActions, ["Review the PR"])
        XCTAssertEqual(c.goalLedger(goal.id).suffix(2).map(\.quotedAction), [nil, nil])
        XCTAssertEqual(c.goalLedger(goal.id).suffix(2).map(\.body), ["Archive: older", "From the other app"])
        XCTAssertEqual(c.goalLedgerDraft(goal.id).text, "half-typed")
    }
}
