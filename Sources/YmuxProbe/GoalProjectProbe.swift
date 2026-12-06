import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalProjectProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-projects-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta"), a = projects.appendingPathComponent("alpha"), b = projects.appendingPathComponent("beta")
        for path in [meta, a, b] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let ui = WorkspaceUIState(model: c)  // the selection a window would have
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let manager = try await c.createSession(projectID: meta.path, title: "Project manager", workspace: meta.path, manager: true, readOnly: true)
        try await c.send(manager, text: "Integration check only: create a goal titled Project links with ordered project_ids [\(a.path), \(b.path)] and human_actions [Review project links]. Do not start workers or other work. Read the goal and verify its order, then reply PROJECT_LINKS_OK.")
        try await waitFor("PROJECT_LINKS_OK", sessionID: manager, coordinator: c)
        guard let goal = c.state.goals?.first(where: { $0.managerID == manager }), goal.projectIDs == [a.path, b.path] else { throw YmuxError.message("New manager did not save ordered projects") }
        ui.selectGoal(goal.id); guard ui.selectedProjectPath == a.path else { throw YmuxError.message("Primary selection failed") }
        try await c.restartHost()
        guard c.state.goals?.first(where: { $0.id == goal.id })?.projectIDs == goal.projectIDs else { throw YmuxError.message("Project order lost on host restart") }
        print("PASS current manager creates and reads ordered project links without workers; host restart retains them")
        for goal in c.state.goals ?? [] { try c.setGoalStatus(goal.id, status: "done") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("GOAL PROJECT PROBE PASS \(root.path)")
    }
}
