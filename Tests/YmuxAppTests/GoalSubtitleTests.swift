import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor final class GoalSubtitleTests: XCTestCase {
    func testGoalSubtitleUsesOnlyOwnerModelAndProjects() {
        var owner = Session(projectID: "/Trip", title: "Lead", workspace: "/Trip", manager: true)
        var goal = Goal(managerID: owner.id, title: "Plan")
        owner.coordinatorGoalID = goal.id
        owner.modelChoice = ModelChoice(provider: .claude, model: "claude-opus-5-5", effort: "")
        goal.projectIDs = ["/Trip"]
        goal.humanActions = ["Pick dates"]
        var snapshot = Snapshot()
        snapshot.settings.metaProject = "/Trip"
        func parts() -> [String]? {
            snapshot.sessions = [owner]
            snapshot.goals = [goal]
            let view = WorkspaceView(state: .init(snapshot), waitingSessionIDs: [owner.id])
            return NextWorkspaceView.subtitle(view, goal.id)
        }
        XCTAssertEqual(parts(), ["claude-opus-5-5", "Trip"])
        goal.status = "done"
        XCTAssertEqual(parts(), ["claude-opus-5-5", "Trip"])
        goal.projectIDs = []
        XCTAssertEqual(parts(), ["claude-opus-5-5"])
        owner.archived = true
        XCTAssertEqual(parts(), [])
        goal.projectIDs = ["/Trip", "/Other"]
        XCTAssertEqual(parts(), ["Trip +1"])
    }
}
