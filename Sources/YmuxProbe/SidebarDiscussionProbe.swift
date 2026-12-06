import Foundation
import YmuxCore

extension Probe {
    @MainActor static func sidebarDiscussionFixture() throws {
        guard let flag = CommandLine.arguments.firstIndex(of: "--note"), CommandLine.arguments.indices.contains(flag + 1) else { throw YmuxError.message("Pass --note with an existing vault file") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-sidebar-discussion-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Review")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.discoverProjects()
        let artifacts = try GoalArtifact.parse([
            ["title": "Project note", "path": CommandLine.arguments[flag + 1]],
            ["title": "Sidebar issue", "url": "https://github.com/yixunx/ymux/issues/51"]
        ]) + [GoalArtifact(title: "Invalid saved link", url: "javascript:alert(1)")]
        let active = try c.createGoal(title: "Review sidebar and discussion", detail: "Context belongs in the discussion. Check links, navigation and the reply draft.", projectIDs: [project.path], workState: .human, humanAction: "Review the compact goal row")
        let empty = try c.createGoal(title: "No artifacts yet", detail: "An empty artifact list should not add a section.", projectIDs: [project.path], workState: .human, humanAction: "Inspect the empty state")
        let child = try c.createGoal(title: "Nested review", detail: "Subgoal navigation remains available.", projectIDs: [project.path], workState: .human, humanAction: "Inspect nested navigation")
        let completed = try c.createGoal(title: "Completed artifact collection", detail: "Completion evidence: all fixture checks passed.", projectIDs: [project.path], workState: .human, humanAction: "Inspect completed artifacts")
        try c.setGoalStatus(completed.id, status: "done")
        var manager = Session(projectID: project.path, title: "Fixture manager", workspace: project.path, manager: true)
        manager.archived = true
        c.state.sessions.append(manager)
        for i in c.state.goals!.indices {
            if c.state.goals![i].id == active.id {
                c.state.goals![i].artifacts = artifacts
                c.state.goals![i].parentLinkSource = nil
                c.state.goals![i].managerID = manager.id
            } else if c.state.goals![i].id == child.id {
                c.state.goals![i].parentGoalID = active.id
            } else if c.state.goals![i].id == completed.id {
                c.state.goals![i].artifacts = (1...20).map { GoalArtifact(title: "Completed output \($0) with a long descriptive title for narrow layouts", url: "https://example.com/output/\($0)") }
                c.state.goals![i].completionEvidence = "All fixture checks passed."
            }
        }
        try c.persist("probe.sidebar_discussion_fixture")
        print("NATIVE_DATA " + c.directory.path)
        print("GOALS " + [active.id, empty.id, child.id, completed.id].joined(separator: " "))
        print("PASS three human-wait goals (including one child), one completed goal, archived blank manager, valid/invalid and twenty-link fixtures; no model work")
    }
}
