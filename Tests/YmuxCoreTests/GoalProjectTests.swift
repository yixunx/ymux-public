import XCTest
@testable import YmuxCore

final class GoalProjectTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-projects-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        c.projects = [Project(name: "Meta", path: "/meta", workspaces: []), Project(name: "Alpha", path: "/alpha", workspaces: []), Project(name: "Beta", path: "/beta", workspaces: [])]
        let manager = Session(projectID: "/meta", title: "Manager", workspace: dir.path, manager: true)
        c.state.sessions = [manager]
        return (c, dir, manager)
    }
    @MainActor func testSessionlessGoalSelectionAndSecondaryNavigation() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try c.updateGoal(managerID: manager.id, args: ["title": "Alpha", "project_ids": ["/alpha", "/beta"]])
        let b = try c.updateGoal(managerID: manager.id, args: ["title": "Beta", "project_ids": ["/beta"]])
        c.ui.selectedID = manager.id
        c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedProjectPath, "/alpha"); XCTAssertEqual(c.ui.selectedID, manager.id)
        c.ui.selectGoal(b.id); XCTAssertEqual(c.ui.selectedProjectPath, "/beta")
        c.ui.selectGoal(a.id); c.ui.openGoalProject(a.id, projectID: "/beta"); XCTAssertEqual(c.ui.selectedProjectPath, "/beta")
        c.ui.openGoalProject(a.id, projectID: "/not-associated"); XCTAssertEqual(c.ui.selectedProjectPath, "/beta")
        c.ui.selectGoal(a.id); XCTAssertEqual(c.ui.selectedProjectPath, "/alpha")
        c.ui.selectedID = manager.id; XCTAssertEqual(c.ui.selectedProjectPath, "/meta")
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testLeadLeftInTheFormerPrimaryProjectOpensTheGoalsCurrentProject() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Moved", "project_ids": ["/alpha"]])
        var lead = Session(projectID: "/alpha", title: "Lead", workspace: "/alpha"); lead.coordinatorGoalID = goal.id
        var worker = Session(projectID: "/alpha", title: "Worker", workspace: "/alpha"); worker.goalID = goal.id
        c.state.sessions += [lead, worker]; c.state.goals?[0].managerID = lead.id
        c.ui.selectGoal(goal.id); c.ui.openConversation(lead.id); XCTAssertEqual(c.ui.selectedProjectPath, "/alpha")
        // The owner keeps its old project until agent work resumes and replaces it (#143).
        try c.setGoalProjects(goal.id, projectIDs: ["/beta", "/alpha"], expectedRevision: c.state.goals![0].revision)
        c.ui.openConversation(lead.id); XCTAssertEqual(c.ui.selectedProjectPath, "/alpha", "Still one of the goal's projects")
        try c.setGoalProjects(goal.id, projectIDs: ["/beta"], expectedRevision: c.state.goals![0].revision)
        XCTAssertEqual(c.ui.selectedProjectPath, "/beta")
        c.ui.selectedID = manager.id; c.ui.selectGoal(goal.id); XCTAssertEqual(c.ui.selectedProjectPath, "/beta")
        c.ui.openConversation(lead.id); XCTAssertEqual(c.ui.selectedProjectPath, "/beta")
        c.ui.openConversation(worker.id); XCTAssertEqual(c.ui.selectedProjectPath, "/alpha", "Workers open their own project")
        XCTAssertEqual(c.notesProjectPath(for: lead), "/beta"); XCTAssertEqual(c.notesProjectPath(for: manager), "/meta")
    }
    @MainActor func testOpenInObsidianUsesTheProjectShownForTheGoal() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try c.updateGoal(managerID: manager.id, args: ["title": "Alpha", "project_ids": ["/alpha", "/beta"]])
        let b = try c.updateGoal(managerID: manager.id, args: ["title": "Beta", "project_ids": ["/beta"]])
        XCTAssertEqual(c.ui.goalNotesProjectPath(a.id), "/alpha")
        c.ui.selectGoal(a.id); c.ui.openGoalProject(a.id, projectID: "/beta")
        XCTAssertEqual(c.ui.goalNotesProjectPath(a.id), "/beta", "The project chosen from the goal's folder menu (#144)")
        XCTAssertEqual(c.ui.goalNotesProjectPath(b.id), "/beta")
        c.ui.selectGoal(b.id); XCTAssertEqual(c.ui.goalNotesProjectPath(a.id), "/alpha")
        XCTAssertNil(c.ui.goalNotesProjectPath("missing"))
    }
    @MainActor func testProjectUpdatesValidatePreserveAndRespectOwnershipAndRevisions() throws {
        let (c, dir, manager) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Explicit", "project_ids": ["/beta", "/alpha"]])
        for invalid: Any in [["/missing"], ["/alpha", "/alpha"], "not-an-array"] {
            XCTAssertThrowsError(try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "project_ids": invalid]))
        }
        let updated = try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": goal.revision, "detail": "Preserve projects"])
        XCTAssertEqual(updated.projectIDs, goal.projectIDs)
        XCTAssertEqual(c.goalInfo(updated)["project_ids"] as? [String], ["/beta", "/alpha"])
        XCTAssertThrowsError(try c.setGoalProjects(goal.id, projectIDs: ["/alpha"], expectedRevision: goal.revision))
        let other = Session(projectID: "/meta", title: "Other", workspace: dir.path, manager: true); c.state.sessions.append(other)
        XCTAssertThrowsError(try c.updateGoal(managerID: other.id, args: ["goal_id": goal.id, "expected_revision": updated.revision, "project_ids": ["/alpha"]]))
        try c.setGoalProjects(goal.id, projectIDs: ["/alpha"], expectedRevision: updated.revision)
        XCTAssertEqual(c.state.goals?.first?.projectIDs, ["/alpha"])
    }
    @MainActor func testExplicitAssociationsSurviveRestartAndCatalogAbsence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-reload-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var owner: Coordinator? = try Coordinator(directory: dir)
        let manager = Session(projectID: "/meta", title: "Manager", workspace: dir.path, manager: true)
        owner!.projects = [Project(name: "Alpha", path: "/alpha", workspaces: []), Project(name: "Beta", path: "/beta", workspaces: [])]
        owner!.state.sessions = [manager]
        let goal = try owner!.updateGoal(managerID: manager.id, args: ["title": "Saved", "project_ids": ["/beta", "/alpha"]])
        owner = nil
        let c = try Coordinator(directory: dir)
        XCTAssertEqual(c.state.goals?.first?.projectIDs, goal.projectIDs)
        c.ui.selectGoal(goal.id)
        XCTAssertEqual(c.ui.selectedProjectPath, "/beta"); XCTAssertEqual(c.goalProjectIDs(c.state.goals![0]), ["/beta", "/alpha"])
    }
}
