import Foundation
import YmuxCore

extension Probe {
    @MainActor static func commentEditFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-comment-edit-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Comment review")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("offline-fixture-no-codex").path
        c.discoverProjects()
        let manager = Session(projectID: project.path, title: "Fixture owner", workspace: project.path, manager: true, readOnly: true)
        c.state.sessions = [manager]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Comment editing verification", "detail": "# Discussion fixture\n\nEdit and delete comments; preserve actions and the reply draft.", "human_actions": ["Review the result"]])
        _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "ledger_message": "Agent original comment: **verified draft**.\n\n- First result\n- Second result", "human_actions": ["Review the result", "Check the evidence"]])
        try c.postGoalLedgerReply(goal.id, text: "User original comment with a typo.")
        try c.acknowledgeInbox(manager.id, ids: c.state.supervisorUpdates!.map(\.id))
        _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "human", "ledger_message": "Agent comment to delete after cancelling once."])
        if CommandLine.arguments.contains("--long-discussion") {
            for n in 1...45 {
                let actions = n < 5 ? ["Review the result"] : n < 40 ? ["Hidden open action"] : ["Hidden open action", "Newest open action"]
                _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": c.state.goals![0].revision, "work_state": "human", "human_actions": actions, "ledger_message": "Discussion post \(n) · 中文 **result**\n\nA concise progress note for long-thread verification."])
                if n == 3 || n == 44 {
                    let entry = c.goalLedger(goal.id).last!
                    try c.deleteGoalLedgerComment(goal.id, entryID: entry.id, expectedRevision: entry.revision ?? 0)
                }
            }
        }
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "REPLY_DRAFT_MUST_SURVIVE"))
        let completed = try c.updateGoal(managerID: manager.id, args: ["title": "Completed comment history", "human_actions": ["Review"]])
        _ = try c.updateGoal(managerID: manager.id, args: ["goal_id": completed.id, "expected_revision": c.state.goals![1].revision, "ledger_message": "Completed goal comment to edit."])
        try c.setGoalStatus(completed.id, status: "done")
        WorkspaceUIState(model: c).selectGoal(goal.id)
        c.state.sessions[0].archived = true
        try c.persist("probe.comment_edit_fixture")
        print("NATIVE_DATA " + c.directory.path)
        print("GOALS " + goal.id + " " + completed.id)
        print("PASS offline disposable discussion fixture; no model work")
    }
}
