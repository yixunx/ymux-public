import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalReorderFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-reorder-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Reorder")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("offline-fixture-no-codex").path
        c.discoverProjects()
        func human(_ title: String) throws -> Goal {
            try c.createGoal(title: title, detail: "Offline sidebar reorder verification.", projectIDs: [project.path], workState: .human, humanAction: "Review")
        }
        for title in ["Reorder Alpha", "Reorder Beta", "Reorder Gamma"] { _ = try human(title) }
        let parent = try human("Family")
        for title in ["Child one", "Child two"] {
            let child = try human(title)
            let index = c.state.goals!.firstIndex { $0.id == child.id }!
            c.state.goals![index].parentGoalID = parent.id
        }
        for title in ["Waiting one", "Waiting two"] {
            let goal = try human(title)
            let index = c.state.goals!.firstIndex { $0.id == goal.id }!
            c.state.goals![index].humanActions = []
            c.state.goals![index].workState = GoalWorkState.external.rawValue
            c.state.goals![index].checks = [GoalCheck(condition: "Fixture", method: "Manual check", nextCheck: Date().addingTimeInterval(86400))]
        }
        for title in ["Completed one", "Completed two"] {
            let goal = try human(title); try c.setGoalStatus(goal.id, status: "done")
        }
        for index in 1...21 { _ = try human(String(format: "Paged goal %02d", index)) }
        try c.persist("probe.goal_reorder_fixture")
        print("NATIVE_DATA " + c.directory.path)
        print("PASS offline fixture: ordered roots, siblings, priority groups, completed goals and pagination; no model work")
    }
}
