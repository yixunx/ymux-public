import XCTest
import YmuxProtocol
@testable import ymux

/// #269: when the phone's Mark as Done asks about running agents, and what each answer sends.
final class FinishGoalTests: XCTestCase {
    func testOnlyAMacThatCanListAndStopAgentsIsAsked() {
        XCTAssertTrue(MarkDoneQuestion.applies(["goal.setStatus", "goal.runningAgents", "goal.stopAgents"]))
        XCTAssertFalse(MarkDoneQuestion.applies(["goal.setStatus"]), "an older Mac: Mark as Done as before")
        XCTAssertFalse(MarkDoneQuestion.applies(["goal.setStatus", "goal.stopAgents"]), "can't list them")
        XCTAssertFalse(MarkDoneQuestion.applies(["goal.setStatus", "goal.runningAgents"]), "would ignore stopAgents")
    }

    func testStopThemTooSendsStopAgentsAndLetThemFinishDoesnt() throws {
        guard case .setStatus(let stop) = MarkDoneQuestion.command(goalID: "g", stopAgents: true, requestID: "r1"),
              case .setStatus(let finish) = MarkDoneQuestion.command(goalID: "g", stopAgents: false, requestID: "r2") else { return XCTFail("not a status change") }
        XCTAssertEqual(stop.status, "done"); XCTAssertEqual(stop.stopAgents, true)
        XCTAssertEqual(finish.status, "done"); XCTAssertNil(finish.stopAgents)
        // Let Them Finish is exactly the Mark as Done an older Mac knows.
        let line = String(decoding: try HostJSON.encoder().encode(finish), as: UTF8.self)
        XCTAssertEqual(line, #"{"goalID":"g","requestID":"r2","status":"done"}"#)
        XCTAssertTrue(String(decoding: try HostJSON.encoder().encode(stop), as: UTF8.self).contains(#""stopAgents":true"#))
    }
}
