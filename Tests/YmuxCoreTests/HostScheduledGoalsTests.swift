import XCTest
@testable import YmuxCore
import YmuxProtocol

/// Scheduled goals over the host API (#266): `scheduledGoals.list` shows what the Mac's
/// page shows, and `scheduledGoal.runNow` is its Run Now, idempotent by request ID.
@MainActor final class HostScheduledGoalsTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let service: HostService; let project: String; let weekly: ScheduledGoal; let paused: ScheduledGoal }
    private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-scheduled-" + UUID().uuidString)
        roots.append(root)
        let project = root.appendingPathComponent("projects/Alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        let start = Date().addingTimeInterval(3 * 86400)
        var weekly = ScheduledGoal(schedule: GoalRepeat(kind: .weekly, start: start, weekdays: [1, 5]))
        weekly.title = "Triage {{timestamp}}"; weekly.detail = "Read the new issues."; weekly.projectIDs = [project.path]
        weekly = try c.saveScheduledGoal(weekly, expectedRevision: nil)
        var paused = ScheduledGoal(schedule: GoalRepeat(kind: .daily, start: start))
        paused.title = "Water the plants"; paused.enabled = false
        paused = try c.saveScheduledGoal(paused, expectedRevision: nil)
        return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), project: project.path, weekly: weekly, paused: paused)
    }
    private func connected(_ s: Setup, pipe: MemoryPipe = MemoryPipe(), timeout: TimeInterval = 5) async throws -> HostClient {
        pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: timeout)
        try await client.connect(pipe.client)
        return client
    }
    /// Waits for the client's queue to empty and returns the command's outcome.
    private func outcome(_ client: HostClient, _ requestID: String) async throws -> HostClient.Outcome? {
        for _ in 0..<200 {
            if let outcome = await client.outcomes[requestID] { return outcome }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    func testListShowsWhatTheMacPageShowsAndTheClientReadsItOnConnect() async throws {
        let s = try fixture()
        XCTAssertTrue(s.service.features.contains("scheduledGoals"))
        XCTAssertEqual(HostAPI.Method.scheduledGoalsList.version, 1); XCTAssertEqual(HostAPI.Method.scheduledGoalRunNow.version, 1)
        let client = try await connected(s)
        let supported = await client.supports(.scheduledGoals)
        XCTAssertTrue(supported)
        let listed = await client.scheduledGoals
        let list = try XCTUnwrap(listed, "read when connecting")
        XCTAssertEqual(list.map(\.id), [s.weekly.id, s.paused.id], "the Mac page's order")
        let weekly = list[0], paused = list[1]
        XCTAssertEqual(weekly.title, "Triage {{timestamp}}"); XCTAssertEqual(weekly.detail, "Read the new issues.")
        XCTAssertEqual(weekly.kind, "weekly"); XCTAssertEqual(weekly.summary, s.weekly.schedule.summary())
        XCTAssertEqual(weekly.projectIDs, [s.project]); XCTAssertEqual(weekly.projectName, "Alpha")
        XCTAssertTrue(weekly.modelLabel.hasPrefix("Default model"), weekly.modelLabel)
        XCTAssertEqual(weekly.nextRun, s.weekly.nextRun); XCTAssertTrue(weekly.enabled)
        XCTAssertNil(weekly.lastRun); XCTAssertEqual(weekly.runCount, 0)
        XCTAssertFalse(paused.enabled); XCTAssertNil(paused.nextRun); XCTAssertNil(paused.projectName)
        // The Mac page's "next …" text.
        XCTAssertEqual(paused.nextText { _ in "x" }, "paused"); XCTAssertEqual(weekly.nextText { _ in "Mon" }, "next Mon")

        // A schedule saved on the Mac shows after a refresh (there are no events for them).
        var later = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: Date().addingTimeInterval(86400)))
        later.title = "Once"
        try s.c.saveScheduledGoal(later, expectedRevision: nil)
        try await client.refresh()
        let refreshed = await client.scheduledGoals
        XCTAssertEqual(refreshed?.count, 3)
        let done = HostAPI.ScheduledGoal(id: "x", title: "t", detail: "", projectIDs: [], modelLabel: "m", kind: "once", summary: "", enabled: false, lastRun: Date(), runCount: 1, revision: 1)
        XCTAssertEqual(done.nextText { _ in "" }, "done", "a one-time schedule that ran")
    }

    /// Run Now from a client takes the Mac's path: a new goal like the schedule's, the run
    /// counted as its last, its next run unchanged, even for a paused schedule. The request
    /// ID becomes the goal's ID, so a resend after a lost response creates nothing more.
    func testRunNowCreatesTheGoalOnceAndKeepsTheNextRun() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let requestID = UUID().uuidString
        await client.send(.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: s.weekly.id, requestID: requestID)))
        guard case .done(let result)? = try await outcome(client, requestID) else { return XCTFail("no result") }
        XCTAssertEqual(result.outcome, "created"); XCTAssertFalse(result.duplicate); XCTAssertEqual(result.goalID, requestID)
        let goal = try XCTUnwrap(s.c.state.goals?.first { $0.id == requestID })
        XCTAssertTrue(goal.title.hasPrefix("Triage 20"), goal.title); XCTAssertEqual(goal.detail, "Read the new issues.")
        XCTAssertEqual(goal.projectIDs, [s.project])
        let after = try XCTUnwrap(s.c.scheduledGoals.first { $0.id == s.weekly.id })
        XCTAssertEqual(after.runCount, 1); XCTAssertEqual(after.lastGoalID, requestID); XCTAssertNotNil(after.lastRun)
        XCTAssertEqual(after.nextRun, s.weekly.nextRun, "Run Now doesn't move the schedule"); XCTAssertTrue(after.enabled)
        // The client reads the list again after the run.
        var listed: HostAPI.ScheduledGoal?
        for _ in 0..<100 {
            listed = await client.scheduledGoals?.first { $0.id == s.weekly.id }
            if listed?.runCount == 1 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(listed?.runCount, 1); XCTAssertEqual(listed?.lastGoalID, requestID)

        // The same request again (a lost response): nothing new.
        let goals = s.c.state.goals?.count
        let again = try s.service.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: s.weekly.id, requestID: requestID))
        XCTAssertTrue(again.duplicate); XCTAssertEqual(again.goalID, requestID)
        XCTAssertEqual(s.c.state.goals?.count, goals); XCTAssertEqual(s.c.scheduledGoals.first { $0.id == s.weekly.id }?.runCount, 1)

        // A paused schedule runs too, and stays paused.
        let pausedRun = try s.service.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: s.paused.id, requestID: UUID().uuidString))
        XCTAssertFalse(pausedRun.duplicate)
        XCTAssertEqual(s.c.state.goals?.first { $0.id == pausedRun.goalID }?.title, "Water the plants")
        let paused = s.c.scheduledGoals.first { $0.id == s.paused.id }
        XCTAssertEqual(paused?.enabled, false); XCTAssertNil(paused?.nextRun)
    }

    func testRunNowRefusals() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let goals = s.c.state.goals?.count ?? 0
        let unknown = UUID().uuidString
        await client.send(.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: UUID().uuidString, requestID: unknown)))
        guard case .failed(let failure)? = try await outcome(client, unknown) else { return XCTFail("expected a refusal") }
        XCTAssertEqual(failure.code, "not_found")
        XCTAssertThrowsError(try s.service.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: s.weekly.id, requestID: "not-a-uuid"))) { error in
            XCTAssertEqual((error as? HostAPI.Failure)?.code, "bad_request")
        }
        // A request ID a reply already used is a conflict, not a new goal.
        var lead = Session(projectID: s.project, title: "Lead", workspace: s.project, manager: true); lead.threadID = "lead"
        s.c.state.sessions = [lead]
        let goal = try s.c.updateGoal(managerID: lead.id, args: ["title": "Launch"])
        let replyID = UUID().uuidString
        _ = try s.service.reply(HostAPI.Reply(goalID: goal.id, text: "hi", requestID: replyID))
        XCTAssertThrowsError(try s.service.runScheduledGoal(HostAPI.ScheduledGoalRun(scheduleID: s.weekly.id, requestID: replyID))) { error in
            XCTAssertEqual((error as? HostAPI.Failure)?.code, "request_conflict")
        }
        XCTAssertEqual(s.c.state.goals?.count, goals + 1, "only the test's own goal")
        XCTAssertEqual(s.c.scheduledGoals.first { $0.id == s.weekly.id }?.runCount ?? 0, 0)
    }

    /// A host without the feature: the client doesn't ask, and an older cache still opens.
    func testOlderHostAndOlderCache() async throws {
        let client = HostClient()
        try await client.loadScheduledGoals()  // not connected, no hello: nothing to do, no error
        let none = await client.scheduledGoals
        XCTAssertNil(none)
        // A snapshot saved before scheduled goals decodes, with none.
        let s = try fixture()
        let connectedClient = try await connected(s)
        let snapshot = await connectedClient.snapshot()
        XCTAssertEqual(snapshot.scheduledGoals?.count, 2)
        var json = try JSONSerialization.jsonObject(with: try HostJSON.encoder().encode(snapshot)) as! [String: Any]
        json["scheduledGoals"] = nil
        let old = try HostJSON.decoder().decode(HostClient.Snapshot.self, from: try JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.scheduledGoals); XCTAssertEqual(old.goals, snapshot.goals)
        let restored = HostClient(restoring: snapshot)
        let kept = await restored.scheduledGoals
        XCTAssertEqual(kept?.count, 2, "shown offline from the cache")
    }
}
