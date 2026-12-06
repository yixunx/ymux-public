import XCTest
@testable import YmuxCore

final class ReplyTargetChoiceTests: XCTestCase {
    private let requests = [(goalID: "g", goalTitle: "Goal", action: "Pick a name"), (goalID: "g", goalTitle: "Goal", action: "Approve the plan"),
                            (goalID: "sub", goalTitle: "Subgoal", action: "Review the draft")]

    func testRequestsAreNumberedInOrderWithSubgoalsNamed() {
        let list = ReplyTargetChoice.choices(goalID: "g", requests: requests, current: nil)
        XCTAssertEqual(list.map(\.key), ["1", "2", "3"])
        XCTAssertEqual(list.map(\.action), ["Pick a name", "Approve the plan", "Review the draft"])
        XCTAssertEqual(list[2].subgoalID, "sub"); XCTAssertEqual(list[2].subgoalTitle, "Subgoal")
        XCTAssertNil(list[0].subgoalID)
        XCTAssertFalse(list.contains { $0.current }, "no request chosen yet, so no way back is offered")
    }

    func testCurrentRequestIsMarkedAndCanBeCleared() {
        let list = ReplyTargetChoice.choices(goalID: "g", requests: requests, current: "Approve the plan")
        XCTAssertEqual(list.filter(\.current).map(\.action), ["Approve the plan"])
        XCTAssertEqual(list.last, ReplyTargetChoice(action: nil, subgoalID: nil, subgoalTitle: nil, key: "0", current: false))
    }

    func testAStaleTargetIsNotOffered() {
        // A request already marked done elsewhere: nothing is current, and no "no request" row.
        let list = ReplyTargetChoice.choices(goalID: "g", requests: requests, current: "Gone")
        XCTAssertEqual(list.count, 3); XCTAssertFalse(list.contains { $0.current })
    }

    func testOnlyNineGetKeys() {
        let many = (1...11).map { (goalID: "g", goalTitle: "Goal", action: "Request \($0)") }
        XCTAssertEqual(ReplyTargetChoice.choices(goalID: "g", requests: many, current: nil).map(\.key), (1...9).map(String.init) + ["", ""])
    }

    /// #228: the reply box opens on the first request; ⌘R steps through them and "none".
    func testReplyBoxOpensOnTheFirstRequestAndCyclesThroughNone() {
        let requests = ["Approve the plan", "Pick a name", "Review the PR"]
        XCTAssertEqual(ReplyTargetCycle.opening(current: nil, requests: requests), "Approve the plan")
        XCTAssertEqual(ReplyTargetCycle.opening(current: "Review the PR", requests: requests), "Review the PR", "a chosen request stays")
        XCTAssertEqual(ReplyTargetCycle.opening(current: "Answered meanwhile", requests: requests), "Approve the plan")
        XCTAssertNil(ReplyTargetCycle.opening(current: nil, requests: []))
        var target: String? = ReplyTargetCycle.opening(current: nil, requests: requests)
        var seen: [String?] = []
        for _ in 0..<5 { target = ReplyTargetCycle.next(after: target, requests: requests); seen.append(target) }
        XCTAssertEqual(seen, ["Pick a name", "Review the PR", nil, "Approve the plan", "Pick a name"])
        XCTAssertEqual(ReplyTargetCycle.next(after: "Answered meanwhile", requests: requests), "Approve the plan")
        XCTAssertNil(ReplyTargetCycle.next(after: nil, requests: []))
        XCTAssertNil(ReplyTargetCycle.next(after: "Only", requests: ["Only"]), "one request alternates with none")
    }
}
