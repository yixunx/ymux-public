import XCTest
@testable import YmuxCore

final class GoalScopedTests: XCTestCase {
    struct Page: Equatable { var expanded = 0; var find: String?; var draft = "" }

    func testEachGoalStartsFromTheInitialValue() {
        var state = GoalScoped(Page())
        XCTAssertEqual(state.value(for: "A"), Page())
        state.update(for: "A") { $0.expanded = 20; $0.find = "crash" }
        XCTAssertEqual(state.value(for: "A"), Page(expanded: 20, find: "crash"))
        // Another goal never sees A's state.
        XCTAssertEqual(state.value(for: "B"), Page())
    }

    func testComingBackToAGoalStartsOverLikeANewPage() {
        var state = GoalScoped(Page())
        state.update(for: "A") { $0.expanded = 20 }
        state.update(for: "B") { $0.find = "x" }
        XCTAssertEqual(state.value(for: "A"), Page(), "only the current goal's value is kept")
        XCTAssertEqual(state.value(for: "B"), Page(find: "x"))
        XCTAssertEqual(state.goalID, "B")
    }

    func testUpdatingANewGoalStartsFromTheInitialValueNotTheLastGoals() {
        var state = GoalScoped(Page())
        state.update(for: "A") { $0.expanded = 20; $0.draft = "for A" }
        state.update(for: "B") { $0.find = "x" }
        XCTAssertEqual(state.value(for: "B"), Page(expanded: 0, find: "x", draft: ""))
    }
}
