import XCTest
import YmuxCore
@testable import YmuxApp

final class AgentTabOrderTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = try Coordinator(directory: directory)
        return (model, directory)
    }

    @MainActor func testReplacedLeadStaysFirstInAgentTabsAndAdjacentCycle() throws {
        let (model, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectID = directory.path

        var oldLead = Session(projectID: projectID, title: "Old lead", workspace: projectID, manager: true)
        var worker = Session(projectID: projectID, title: "Worker", workspace: projectID)
        var newLead = Session(projectID: projectID, title: "New lead", workspace: projectID, manager: true)
        var sideChat = Session(projectID: projectID, title: "Side chat", workspace: projectID, manager: false)

        var goal = Goal(managerID: newLead.id, title: "Standing goal")
        goal.projectIDs = [projectID]
        goal.coordinatorGeneration = 53
        oldLead.coordinatorGoalID = goal.id; oldLead.coordinatorGeneration = 52; oldLead.archived = true
        worker.goalID = goal.id; worker.parentID = newLead.id; worker.activity = "Idle"
        newLead.coordinatorGoalID = goal.id; newLead.coordinatorGeneration = 53; newLead.activity = "Running"
        sideChat.standalone = true; sideChat.sideChatGoalID = goal.id; sideChat.activity = "Idle"

        model.state.goals = [goal]
        // Worker sits before the replacement lead in state.sessions, matching fresh_lead / worker reuse.
        model.state.sessions = [oldLead, worker, newLead, sideChat]

        let tabs = AgentActions.tabSessions(model.view, goal.id)
        XCTAssertEqual(tabs.map { $0.id }, [newLead.id, worker.id, sideChat.id])

        model.ui.selectGoal(goal.id)
        model.ui.selectedID = newLead.id
        XCTAssertEqual(AgentActions.adjacentTab(model, step: 1)?.id, worker.id)
        XCTAssertEqual(AgentActions.adjacentTab(model, step: -1)?.id, sideChat.id)
    }

    @MainActor func testGoalManagerOwnerStaysFirstAndHistoryOnlyOwnerIsExcluded() throws {
        let (model, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectID = directory.path

        var front = Session(projectID: projectID, title: "Goal manager", workspace: projectID, manager: true)
        front.activity = "Idle"
        var worker = Session(projectID: projectID, title: "Worker", workspace: projectID)
        var sideChat = Session(projectID: projectID, title: "Side chat", workspace: projectID, manager: false)

        var goal = Goal(managerID: front.id, title: "Manager owned")
        goal.projectIDs = [projectID]
        worker.goalID = goal.id; worker.parentID = front.id
        sideChat.standalone = true; sideChat.sideChatGoalID = goal.id

        model.state.goals = [goal]
        model.state.sessions = [worker, front, sideChat]

        XCTAssertEqual(AgentActions.tabSessions(model.view, goal.id).map { $0.id }, [front.id, worker.id, sideChat.id])

        // A migrated history-only owner is excluded consistently with goalCanvasSessions.
        model.state.sessions[1].retiredAt = Date()
        XCTAssertEqual(AgentActions.tabSessions(model.view, goal.id).map { $0.id }, [worker.id, sideChat.id])
    }
}
