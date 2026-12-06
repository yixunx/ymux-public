import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalUIProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-ui-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("meta"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let path = projects.appendingPathComponent("meta").path
        let manager = try await c.createSession(projectID: path, title: "UI Alpha manager", workspace: path, manager: true, readOnly: true)
        try await c.send(manager, text: "Brief UI integration check. Reply GOAL_UI_BASELINE only, without tools.")
        try await waitFor("GOAL_UI_BASELINE", sessionID: manager, coordinator: c)
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Review launch evidence", "detail": "Private integration check. After the user reports completing Review screenshot, read and acknowledge the contextual user completion message in your inbox and record UI_ACTION_CONFIRMED as completion_evidence. Clear human_actions and external_checks. No delegation or other work is necessary.", "human_actions": ["Review screenshot"]])
        if CommandLine.arguments.contains("--seed") {
            let beta = try await c.createSession(projectID: path, title: "UI Beta manager", workspace: path, manager: true, readOnly: true)
            let first = try await c.createSession(projectID: path, title: "UI Launch worker", workspace: path, manager: false, readOnly: true, parentID: manager)
            let second = try await c.createSession(projectID: path, title: "UI Docs worker", workspace: path, manager: false, readOnly: true, parentID: manager)
            try c.assignGoal(first, goalID: goal.id, managerID: manager, expectedRevision: c.state.sessions.first { $0.id == first }!.revision)
            let docs = try c.updateGoal(managerID: manager, args: ["title": "Review documentation", "detail": "Documentation context for full-row disclosure.", "human_actions": ["Review docs"]])
            try c.assignGoal(second, goalID: docs.id, managerID: manager, expectedRevision: c.state.sessions.first { $0.id == second }!.revision)
            _ = try c.updateGoal(managerID: beta, args: ["title": "Beta approval", "human_actions": ["Approve Beta preview"]])
            _ = try c.updateGoal(managerID: beta, args: ["title": "Ready evidence", "completion_evidence": "Private QA fixture complete"])
            for index in 1...20 { _ = try c.updateGoal(managerID: index % 2 == 0 ? manager : beta, args: ["title": String(format: "Backlog %02d", index), "human_actions": ["Choose the next step"]]) }
            let snoozed = try c.updateGoal(managerID: beta, args: ["title": "Snoozed decision", "human_actions": ["Choose date"]])
            try c.setGoalStatus(snoozed.id, status: "snoozed", until: Date().addingTimeInterval(86400))
            let done = try c.updateGoal(managerID: beta, args: ["title": "Completed milestone"])
            try c.setGoalStatus(done.id, status: "done")
            // Deliberately unresolved reviews keep the native presentation fixture quiet.
            for index in c.state.goals!.indices where c.state.goals![index].status == "active" { c.state.goals?[index].reviewState = "unknown" }
            for index in c.state.sessions.indices { c.state.sessions[index].x = 180 + Double(index % 2) * 330; c.state.sessions[index].y = 150 + Double(index / 2) * 230 }
            try c.persist("probe.goal_ui_seed")
            try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("seed.json"))
            print("GOAL UI SEED \(root.path)")
            return
        }
        let other = try c.updateGoal(managerID: manager, args: ["title": "Unrelated goal", "human_actions": ["Choose a date"]])
        let before = c.state.receipts.count
        try c.renameGoal(goal.id, title: "Renamed launch review", expectedRevision: goal.revision)
        try c.moveGoal(other.id, direction: -1, among: [goal.id, other.id])
        guard c.state.receipts.count == before else { throw YmuxError.message("Rename/reorder dispatched a turn") }
        try c.completeHumanAction(goal.id, action: "Review screenshot")
        c.startMaintenance()
        try await awaitCondition("human action reconciliation", timeout: 180) {
            c.state.goals?.contains { $0.id == goal.id && $0.completionEvidence.contains("UI_ACTION_CONFIRMED") && $0.humanActions.isEmpty } == true && c.state.sessions.first { $0.id == manager }?.activity == "Idle"
        }
        guard c.state.goals?.first(where: { $0.id == other.id })?.revision == other.revision,
              c.state.goals?.first(where: { $0.id == goal.id })?.title == "Renamed launch review",
              c.state.goals?.first(where: { $0.id == goal.id })?.humanActionCompletions == nil,
              c.state.receipts.count == before + 1 else { throw YmuxError.message("Action review changed unrelated goal, title, or duplicated dispatch") }
        print("PASS real manager reads user completion, continues affected goal once, preserves renamed title and unrelated goal; rename/reorder start no turns")
        c.stopMaintenance(); try await c.restartHost()
        guard c.orderedGoals.first?.id == other.id, c.state.goals?.first(where: { $0.id == goal.id })?.humanActionCompletions == nil else { throw YmuxError.message("Restart lost interaction state") }
        print("GOAL UI PROBE PASS \(root.path)")
    }
}
