import XCTest
import YmuxProtocol
@testable import ymux

/// #293: a goal that needs you while an agent works on it says both, as the Mac's sidebar
/// shows it; one that only needs you, or only works, reads as before.
final class GoalStatusTests: XCTestCase {
    private func goal(_ phase: String, running: Bool, status: String = "active", actions: [String] = []) -> HostAPI.GoalSummary {
        let titles = ["needsYou": "Needs you", "working": "Working", "waiting": "Waiting", "idle": "Idle", "done": "Done"]
        return HostAPI.GoalSummary(id: phase, title: "Goal", status: status, viewStatus: status, phase: phase, phaseTitle: titles[phase]!,
                                   needsYouCount: actions.count, humanActions: actions, unseen: false, unseenUpdates: false, unseenReviewReplies: false,
                                   running: running, starred: false, projectIDs: [], order: 0, updatedAt: Date())
    }

    func testANeedsYouGoalWithAnAgentWorkingSaysBoth() {
        let both = goal("needsYou", running: true, actions: ["Bring the phone near the Mac"])
        XCTAssertTrue(GoalStatus.agentWorking(both))
        XCTAssertEqual(GoalStatus.title(both), "Needs you · Agent working")
        // The Needs you tab's request rows say it after the goal's title.
        let request = GoalGroups.requests([both]).first!
        XCTAssertTrue(GoalStatus.agentWorking(request.goal))
    }

    func testOtherGoalsReadAsBefore() {
        let needsYou = goal("needsYou", running: false, actions: ["Pick one"])
        XCTAssertFalse(GoalStatus.agentWorking(needsYou))
        XCTAssertEqual(GoalStatus.title(needsYou), "Needs you", "nothing running: as before")
        let working = goal("working", running: true)
        XCTAssertTrue(GoalStatus.agentWorking(working), "its dot keeps its ring")
        XCTAssertEqual(GoalStatus.title(working), "Working")
        XCTAssertEqual(GoalStatus.title(goal("waiting", running: true)), "Waiting", "only Needs you adds the words, as on the Mac")
        XCTAssertEqual(GoalStatus.title(goal("idle", running: false)), "Idle")
        let done = goal("done", running: true, status: "done")
        XCTAssertFalse(GoalStatus.agentWorking(done), "a finished goal isn't shown as worked on")
        XCTAssertEqual(GoalStatus.title(done), "Done")
    }
}
