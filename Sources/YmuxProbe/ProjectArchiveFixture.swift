import Foundation
import YmuxCore

extension Probe {
    /// `--project-archive-fixture` (#298): a made-up projects folder with projects in use, idle
    /// ones Tidy Up Projects suggests, and archived ones, two of them with goals (one open, so its
    /// project keeps its section when grouped by project). No sessions or agents.
    @MainActor static func projectArchiveFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-archive-" + UUID().uuidString)
        let folder = root.appendingPathComponent("projects")
        let day: TimeInterval = 86_400
        // name, goal line, days since the folder changed
        let projects: [(String, String, Double)] = [
            ("0_meta", "Route unassigned goals to their work projects.", 1),
            ("03_side_quest", "Try a weekend idea.", 200),
            ("05_tax_return_2024", "File the 2024 tax return and keep the receipts together.", 150),
            ("08_old_blog", "Move the old blog to a static site.", 300),
            ("12_garden_planner", "Plan the spring beds and the watering schedule.", 2),
            ("14_conference_talk", "Write and rehearse the conference talk.", 80),
            ("17_kitchen_reno", "Collect quotes for the kitchen renovation.", 95),
            ("22_reading_notes", "Keep notes on what I read.", 40),
            ("31_ymux", "Build and maintain a personal app for coding agent orchestration.", 1),
        ]
        for (name, goal, _) in projects {
            let path = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try "# \(name)\n\n## Goal\n\n\(goal)\n\n## TODO\n".write(to: path.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
        }
        for (name, _, days) in projects {
            let date = Date().addingTimeInterval(-days * day), path = folder.appendingPathComponent(name)
            for item in [path.appendingPathComponent("PROJECT.md").path, path.path] { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item) }
        }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = folder.path
        c.discoverProjects()
        func id(_ name: String) -> String { c.projects.first { $0.name == name }!.id }
        c.state.settings.metaProject = id("0_meta")
        func goal(_ title: String, _ project: String, days: Double, done: Bool, action: String = "Take a look") throws {
            let made = try c.createGoal(title: title, detail: "Fixture goal.", projectIDs: [id(project)], workState: .human, humanAction: action)
            if done { try c.setGoalStatus(made.id, status: "done") }
            let i = c.state.goals!.firstIndex { $0.id == made.id }!, when = Date().addingTimeInterval(-days * day)
            for j in c.state.goals![i].ledgerEntries!.indices { c.state.goals![i].ledgerEntries![j].createdAt = when }
            if done { c.state.goals![i].completedAt = when }
        }
        try goal("Choose what goes in bed 2", "12_garden_planner", days: 1, done: false, action: "Choose between tomatoes and peppers")
        try goal("Ship project archiving", "31_ymux", days: 0.2, done: false, action: "Review the Tidy Up sheet")
        try goal("File the amendment", "05_tax_return_2024", days: 3, done: false, action: "Sign the amended return")
        try goal("Gather the receipts", "05_tax_return_2024", days: 120, done: true)
        try goal("Export the posts", "08_old_blog", days: 280, done: true)
        try goal("Draft the outline", "14_conference_talk", days: 45, done: true)
        try goal("Rehearse with a timer", "14_conference_talk", days: 38, done: true)
        try goal("Notes on the last book", "22_reading_notes", days: 10, done: true)
        if !CommandLine.arguments.contains("--no-archive") {
            for name in ["03_side_quest", "05_tax_return_2024", "08_old_blog"] { try c.setProjectArchived(id(name), archived: true) }
        }
        try c.persist("probe.project_archive_fixture")
        print("NATIVE_DATA " + c.directory.path)
        print("PROJECTS " + folder.path)
        print("TIDY_UP " + c.view.tidyUpCandidates().map(\.project.name).joined(separator: ","))
        print("ARCHIVED " + c.view.archivedCatalogProjects.map(\.name).joined(separator: ","))
    }
}
