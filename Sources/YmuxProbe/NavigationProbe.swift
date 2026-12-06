import Foundation
import YmuxCore

extension Probe {
    /// A separate host/data seed for native signed Dev navigation checks.
    @MainActor static func navigationProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-navigation-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        for name in ["0_meta", "Alpha", "Beta", "Empty"] + (0..<100).map({ "Project_\($0)" }) {
            try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let meta = projects.appendingPathComponent("0_meta").path, alpha = projects.appendingPathComponent("Alpha").path, beta = projects.appendingPathComponent("Beta").path
        let manager = try await c.createSession(projectID: meta, title: "Navigation manager", workspace: meta, manager: true, readOnly: true)
        try await c.send(manager, text: "Private navigation fixture. Reply NAVIGATION_READY only; no tools, delegation or other work.")
        try await waitFor("NAVIGATION_READY", sessionID: manager, coordinator: c)
        let worker = try await c.createSession(projectID: alpha, title: "Alpha navigation worker", workspace: alpha, manager: false, readOnly: true, parentID: manager)
        try await c.send(worker, text: "Private navigation fixture. Reply ALPHA_READY only; no tools or other work.")
        try await waitFor("ALPHA_READY", sessionID: worker, coordinator: c)
        var launch = Goal(managerID: manager, title: "Launch café search")
        launch.projectIDs = [alpha, beta]; launch.humanActions = ["Review navigation"]
        launch.detail = "# Navigation fixture\n\nOpen this discussion from **⌘P** or the project sidebar."
        var done = Goal(managerID: manager, title: "Completed navigation milestone"); done.status = "done"; done.projectIDs = [beta]; done.completedAt = Date()
        var snoozed = Goal(managerID: manager, title: "Later navigation task"); snoozed.status = "snoozed"; snoozed.projectIDs = [alpha]
        var child = Goal(managerID: manager, title: "Nested navigation goal"); child.parentGoalID = launch.id; child.projectIDs = [beta]; child.humanActions = ["Review child"]
        c.state.goals = [launch, done, snoozed, child] + (0..<100).map { i in
            var goal = Goal(managerID: manager, title: "Navigation background goal \(i)"); goal.status = "done"; goal.projectIDs = [alpha]; return goal
        }
        if let i = c.state.sessions.firstIndex(where: { $0.id == worker }) { c.state.sessions[i].goalID = launch.id }
        c.state.supervisorUpdates = []
        try c.saveGoalLedgerDraft(launch.id, draft: GoalLedgerDraft(text: "Keep this unsent draft across navigation"))
        try c.persist("probe.navigation_seed")
        var snapshot = c.state; snapshot.goalLedgerDrafts = [launch.id: c.goalLedgerDraft(launch.id)]
        try JSONEncoder().encode(snapshot).write(to: root.appendingPathComponent("seed.json"))
        print("NAVIGATION SEED \(root.path)")
        print("PASS private manager and worker conversations ready; 104 projects/goals, multi-project, empty, completed, snoozed, child and unsent draft fixtures")
    }
}
