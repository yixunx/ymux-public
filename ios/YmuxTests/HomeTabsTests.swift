import XCTest
import YmuxProtocol
@testable import ymux

/// #266: the connection icon's status and badge, a Run Now's progress, and the Scheduled
/// tab's texts.
final class HomeTabsTests: XCTestCase {
    func testConnectionStatusSaysWhatTheLineSaidAndPicksTheBadge() {
        let connected = ConnectionStatus.of(.connected, hostName: "studio", updatedAt: nil)
        XCTAssertEqual(connected.text, "Connected to studio"); XCTAssertNil(connected.detail)
        XCTAssertEqual(connected.badge.symbol, "checkmark.circle.fill")
        XCTAssertEqual(ConnectionStatus.of(.connecting, hostName: nil, updatedAt: nil).text, "Connecting to your Mac…")
        XCTAssertEqual(ConnectionStatus.of(.connecting, hostName: nil, updatedAt: nil).badge.symbol, "ellipsis.circle.fill")
        let now = Date()
        let offline = ConnectionStatus.of(.offline("Details: studio: can't resolve the name (-1003)"), hostName: "studio", updatedAt: now.addingTimeInterval(-300), now: now)
        XCTAssertTrue(offline.text.hasPrefix("Offline · updated "), offline.text)
        XCTAssertNotEqual(offline.text, "Offline · updated ")
        XCTAssertEqual(offline.detail, "Details: studio: can't resolve the name (-1003)", "why, for the sheet and VoiceOver")
        XCTAssertEqual(offline.badge.symbol, "xmark.circle.fill")
        XCTAssertEqual(ConnectionStatus.of(.offline(nil), hostName: nil, updatedAt: nil).text, "Offline", "never connected")
        XCTAssertEqual(ConnectionStatus.of(.unpaired, hostName: nil, updatedAt: nil).text, "Not paired")
        XCTAssertNotEqual(connected.badge.color, offline.badge.color)
    }

    func testRunNowProgressFollowsTheQueueAndTheOutcome() {
        let id = UUID().uuidString
        let run = HostClient.Command.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: "s", requestID: id))
        XCTAssertNil(ScheduleRunState.of(id, queue: [], outcomes: [:]), "never run from this phone")
        XCTAssertEqual(ScheduleRunState.of(id, queue: [run], outcomes: [:]), .sending, "queued or on its way")
        XCTAssertEqual(ScheduleRunState.of(id, queue: [], outcomes: [id: .done(HostAPI.CommandResult(outcome: "created", duplicate: false, goalID: id))]), .created(goalID: id))
        XCTAssertEqual(ScheduleRunState.of(id, queue: [], outcomes: [id: .failed(HostAPI.Failure(.notFound, "No scheduled goal s"))]), .failed("No scheduled goal s"))
    }

    func testARunNowSurvivesTheCacheAndAnOldCacheOpens() throws {
        let run = HostClient.Command.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: "s", requestID: UUID().uuidString))
        let item = HostAPI.ScheduledGoal(id: "s", title: "Triage {{timestamp}}", detail: "", projectIDs: [], modelLabel: "Default model", kind: "daily",
                                         summary: "Every day at 09:00", enabled: true, nextRun: Date(timeIntervalSince1970: 1_000_000), runCount: 0, revision: 1)
        let snapshot = HostClient.Snapshot(hello: nil, goals: [:], details: [:], discussions: [:], watched: [], queue: [run], outcomes: [:], updatedAt: nil, projects: [], models: [], scheduledGoals: [item])
        let data = try HostJSON.encoder().encode(snapshot)
        let back = try HostJSON.decoder().decode(HostClient.Snapshot.self, from: data)
        XCTAssertEqual(back.queue, [run]); XCTAssertEqual(back.scheduledGoals, [item])
        XCTAssertNil(back.queue.first?.goalID, "a Run Now isn't any goal's reply")
        XCTAssertEqual(item.nextText { _ in "Mon 1 Jan 09:00" }, "next Mon 1 Jan 09:00")
    }

    /// #280: the Manager tab is where a new install opens, and an older Mac's phone shows Needs you instead.
    func testManagerTabFallsBackWithoutTheFeature() {
        XCTAssertEqual(HomeTab.shown("manager", managerAvailable: true), "manager")
        XCTAssertEqual(HomeTab.shown("manager", managerAvailable: false), "needsYou")
        XCTAssertEqual(HomeTab.shown("goals", managerAvailable: false), "goals")
        let message = HostClient.Command.messageManager(HostAPI.ManagerMessage(text: "Hi", requestID: "r"))
        XCTAssertTrue(message.isManager); XCTAssertNil(message.goalID); XCTAssertEqual(message.text, "Hi")
        XCTAssertEqual(message.with(text: "Hello").text, "Hello")
        let clear = HostClient.Command.clearManager(HostAPI.ManagerClear(requestID: "c"))
        XCTAssertTrue(clear.isManager); XCTAssertNil(clear.text); XCTAssertEqual(clear.summary, "Clear the goal manager")
    }
}
