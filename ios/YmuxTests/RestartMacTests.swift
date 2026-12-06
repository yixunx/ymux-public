import XCTest
import YmuxProtocol
@testable import ymux

/// #289: the phone watches a restart of the Mac's ymux until a new instance answers.
final class RestartMacTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private func next(_ current: RestartProgress?, connected: Bool, instance: String?, after seconds: TimeInterval) -> RestartProgress? {
        RestartProgress.next(current, connected: connected, instanceID: instance, version: "0.196.0", mac: "studio", now: start.addingTimeInterval(seconds), timeout: 120)
    }

    func testOnlyANewInstanceMeansItRestarted() {
        let asked = RestartProgress.restarting(since: start, from: "old", version: "0.195.0")
        XCTAssertEqual(next(asked, connected: true, instance: "old", after: 1), asked, "the old app stays connected for a moment after it said yes")
        XCTAssertEqual(next(asked, connected: false, instance: "old", after: 5), asked, "offline while it quits and opens")
        XCTAssertEqual(next(asked, connected: true, instance: "new", after: 9), .restarted(version: "0.196.0"))
        // The same app still answering half a minute later never restarted.
        guard case .failed(let text, _)? = next(asked, connected: true, instance: "old", after: 31) else { return XCTFail("didn't restart") }
        XCTAssertTrue(text.contains("didn't restart"), text)
        XCTAssertEqual(next(asked, connected: false, instance: "old", after: 31), asked, "offline is still on its way back")
    }

    func testItGivesUpAfterTheTimeoutAndStillNoticesALateReturn() {
        let asked = RestartProgress.restarting(since: start, from: "old", version: "0.195.0")
        guard case .failed(let text, let from)? = next(asked, connected: false, instance: "old", after: 121) else { return XCTFail("should give up") }
        XCTAssertEqual(from, "old")
        XCTAssertTrue(text.contains("studio") && text.contains("restart.log"), text)
        // The same app answering again (the restart never happened) is still a failure…
        let failed = RestartProgress.failed(text, from: "old")
        XCTAssertEqual(next(failed, connected: true, instance: "old", after: 130), failed)
        // …but a new one, opened late or by hand, is the restart done.
        XCTAssertEqual(next(failed, connected: true, instance: "new", after: 300), .restarted(version: "0.196.0"))
        XCTAssertNil(next(nil, connected: true, instance: "new", after: 1), "no restart, nothing to say")
    }

    func testTheConnectionReadsRestartingInsteadOfOffline() {
        let status = ConnectionStatus.of(.offline("Details: refused"), hostName: "studio", updatedAt: nil, restarting: true)
        XCTAssertEqual(status.text, "Restarting ymux on studio…"); XCTAssertEqual(status.tone, .connecting); XCTAssertNil(status.detail)
        XCTAssertEqual(ConnectionStatus.of(.offline(nil), hostName: "studio", updatedAt: nil).tone, .offline)
    }

    func testTheQuestionSaysWhatHappensToTheAgents() {
        let lead = HostAPI.RunningAgent(sessionID: "1", title: "Lead", role: "Lead of “Ship it”", activity: "Working")
        let background = HostAPI.RunningAgent(sessionID: "2", title: "Tests", role: "Worker on “Ship it”", activity: "Background task: npm test")
        XCTAssertTrue(RestartMacSheet.agentsNote([lead]).contains("each goal's lead picks its goal up again"))
        XCTAssertFalse(RestartMacSheet.agentsNote([lead]).contains("background tasks end"))
        XCTAssertTrue(RestartMacSheet.agentsNote([lead, background]).contains("Claude Code background tasks end with ymux."))
    }
}
