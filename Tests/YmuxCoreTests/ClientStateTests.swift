import XCTest
@testable import YmuxCore

/// Selection and navigation are each client's own (`WorkspaceUIState`); the host only
/// takes hints from clients and tells them what happened (docs/architecture.md, "Client state").
final class ClientStateTests: XCTestCase {
    @MainActor private func host() throws -> (Coordinator, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-client-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        c.projects = [Project(name: "Alpha", path: "/alpha", workspaces: [])]
        return (c, dir)
    }

    @MainActor func testTwoClientsSelectOnTheirOwnAndEachFollowsAnArchive() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: dir.path, manager: true)
        let goal = Goal(managerID: lead.id, title: "Ship")
        var helper = Session(projectID: "/alpha", title: "Helper", workspace: dir.path); helper.goalID = goal.id
        let other = Session(projectID: "/alpha", title: "Other", workspace: dir.path)
        c.state.sessions = [lead, helper, other]; c.state.goals = [goal]
        let mac = WorkspaceUIState(model: c), phone = WorkspaceUIState(model: c)

        mac.selectGoal(goal.id); mac.selectedID = helper.id
        phone.selectedID = other.id
        XCTAssertEqual(mac.selectedGoalID, goal.id)
        XCTAssertNil(phone.selectedGoalID, "one client's goal selection isn't another's")
        XCTAssertEqual(c.prioritizedSessionIDs, [other.id], "the client that selected last gives the restore hint")

        // The host archives the helper; only the client that had it selected moves, to the goal's lead (#128).
        try c.archive(helper.id)
        XCTAssertEqual(mac.selectedID, lead.id)
        XCTAssertEqual(phone.selectedID, other.id)
    }

    @MainActor func testAHostWithoutClientsSelectsNothing() async throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        c.state.sessions = [Session(projectID: "/alpha", title: "Lead", workspace: dir.path, manager: true)]
        c.tellClients(.connected)
        XCTAssertTrue(c.prioritizedSessionIDs.isEmpty)
        let ui = WorkspaceUIState(model: c)
        c.tellClients(.connected)
        XCTAssertEqual(ui.selectedID, c.state.sessions[0].id, "a client with nothing selected picks a session once connected")
        XCTAssertEqual(c.prioritizedSessionIDs, [c.state.sessions[0].id])
    }

    @MainActor func testViewingIsTheUnionOfWhatClientsReport() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: dir.path, manager: true)
        var a = Goal(managerID: lead.id, title: "A"), b = Goal(managerID: lead.id, title: "B")
        a.unseenUpdateAt = Date(); b.unseenUpdateAt = Date()
        c.state.sessions = [lead]; c.state.goals = [a, b]
        let mac = WorkspaceUIState(model: c), phone = WorkspaceUIState(model: c)

        mac.viewedGoalID = a.id
        XCTAssertNil(c.state.goals![0].unseenUpdateAt, "showing a goal marks its updates seen")
        XCTAssertNotNil(c.state.goals![1].unseenUpdateAt)
        phone.viewedGoalID = a.id; phone.viewedGoalID = b.id
        XCTAssertNil(c.state.goals![1].unseenUpdateAt)
        XCTAssertTrue(c.isGoalViewed(a.id) && c.isGoalViewed(b.id))
        mac.viewedGoalID = nil
        XCTAssertFalse(c.isGoalViewed(a.id), "nobody shows A any more")
        XCTAssertTrue(c.isGoalViewed(b.id))
        phone.viewedReviewGuideID = "guide-of-a"
        XCTAssertTrue(c.isReviewGuideViewed("guide-of-a")); XCTAssertFalse(c.isGoalViewed(a.id), "a review isn't the discussion")
    }

    @MainActor func testWindowSelectionsSwapWithoutNavigating() throws {
        let (c, dir) = try host(); defer { try? FileManager.default.removeItem(at: dir) }
        let lead = Session(projectID: "/alpha", title: "Lead", workspace: dir.path, manager: true)
        let a = Goal(managerID: lead.id, title: "A"), b = Goal(managerID: lead.id, title: "B")
        c.state.sessions = [lead]; c.state.goals = [a, b]
        let ui = WorkspaceUIState(model: c)
        ui.openGoalDiscussion(a.id)
        let first = ui.windowSelection, requests = ui.goalDiscussionRequest
        ui.openGoalDiscussion(b.id)                  // another window is active now
        ui.restore(first)                            // the first window is key again
        XCTAssertEqual(ui.windowSelection, first)
        XCTAssertEqual(ui.goalDiscussionRequest, requests + 1, "restoring asks no window to navigate")
    }
}
