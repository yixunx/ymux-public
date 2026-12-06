import Foundation
import YmuxCore

extension Probe {
    @MainActor static func projectIconsFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-icons-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path
        let support = try c.createProject(name: "Support_issues", goal: "Investigate support requests")
        let travel = try c.createProject(name: "Alpha", goal: "Plan a vacation itinerary")
        let music = try c.createProject(name: "Piano", goal: "Practice improvisation")
        _ = try c.createProject(name: "General", goal: "An uncategorized project")
        _ = try c.createGoal(title: "Review support issues", detail: "Inspect the primary project icon.", projectIDs: [support.id, travel.id], workState: .human, humanAction: "Inspect icons without sending a reply")
        _ = try c.createGoal(title: "Plan the itinerary", detail: "Inspect the icon suggested from the project goal.", projectIDs: [travel.id], workState: .human, humanAction: "Inspect icons")
        let completed = try c.createGoal(title: "Practice a song", detail: "Completed goal icon fixture.", projectIDs: [music.id], workState: .human, humanAction: "Inspect icons")
        try c.setGoalStatus(completed.id, status: "done")
        try c.persist("probe.project_icons_fixture")
        print("NATIVE_DATA " + c.directory.path)
        print("PASS four projects with name/description/fallback icons, two human-wait goals and one completed goal; zero sessions")
    }
}
