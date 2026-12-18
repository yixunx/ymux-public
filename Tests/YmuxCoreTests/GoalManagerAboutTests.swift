import XCTest
@testable import YmuxCore

/// A message to the goal manager from an Inbox item says which goal and request it's about (#398).
final class GoalManagerAboutTests: XCTestCase {
    func testTheMessageLinksTheGoalAndQuotesTheRequest() {
        let about = GoalManagerAbout(goalID: "G1", goalTitle: "Refresh the docs site", hostName: nil, request: "Decide where to fix the API reference links")
        XCTAssertEqual(about.message("Is there a goal for the SDK docs?"),
                       "About [Refresh the docs site](ymux://goal?id=G1), its request “Decide where to fix the API reference links”:\n\nIs there a goal for the SDK docs?")
        XCTAssertEqual(about.label, "Refresh the docs site · Decide where to fix the API reference links")
    }

    func testARemoteGoalNamesItsHost() {
        let about = GoalManagerAbout(goalID: "G2", goalTitle: "Ship it", hostName: "Work Mac", request: nil)
        XCTAssertEqual(about.message("  Status?  "), "About [Ship it](ymux://goal?id=G2) on Work Mac:\n\nStatus?")
        XCTAssertEqual(about.label, "Ship it")
    }

    func testTheTitleIsEscapedAndALongRequestIsOneShortLine() {
        let long = "Pick one:\n- [a](https://x)\n- b " + String(repeating: "x", count: 400)
        let about = GoalManagerAbout(goalID: "G3", goalTitle: "Fix [beta] *now*", hostName: nil, request: long)
        let line = about.message("ok").components(separatedBy: "\n\n")[0]
        XCTAssertTrue(line.hasPrefix(#"About [Fix &#91;beta&#93; \*now\*](ymux://goal?id=G3), its request “Pick one: - a - b x"#), line)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertLessThanOrEqual(line.count, 320)
        XCTAssertTrue(line.hasSuffix("…”:"), line)
    }
}
