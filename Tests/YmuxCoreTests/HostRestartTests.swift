import XCTest
@testable import YmuxCore
import YmuxProtocol

/// Restarting the Mac's ymux from the phone (#289): `host.restartInfo` says what a restart
/// would interrupt, and `host.restart` hands the restart to the app's restarter once,
/// over the wire through `HostClient`. A host without a restarter (ymuxd, older Macs)
/// doesn't list the feature.
@MainActor final class HostRestartTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    /// Stands in for the Mac app's `AppRestart`: records restarts, never quits anything.
    final class FakeRestarter: HostRestarter {
        var versions: (running: String, installed: String?) = ("0.195.0 (build 1)", "0.196.0 (build 2)")
        var blocker: String?
        var failure: Error?
        private(set) var restarts: [String] = []
        func restart(source: String) throws {
            if let failure { throw failure }
            restarts.append(source)
            blocker = "ymux is already restarting"
        }
    }

    private struct Setup { let c: Coordinator; let service: HostService; let lead: String, worker: String, background: String, waiting: String, idle: String, manager: String, codex: String }
    /// A goal with a lead and a worker in turns, a worker with only background tasks, one
    /// waiting for messages, an idle one, the goal manager in a turn and an archived
    /// session with a stale turn.
    private func fixture() throws -> Setup {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-restart-" + UUID().uuidString)
        roots.append(dir)
        let c = try Coordinator(directory: dir)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        func session(_ title: String, manager: Bool = false, provider: AgentProvider = .claude) -> Session {
            var s = Session(projectID: "meta", title: title, workspace: dir.path, manager: manager)
            s.threadID = title + "-thread"; s.activity = "Idle"
            s.modelChoice = ModelChoice(provider: provider, model: "test", effort: "low")
            return s
        }
        var front = session("Front", manager: true); front.activeTurn = "front-turn"; front.activity = "Running"
        var goal = Goal(managerID: "", title: "Ship it")
        var lead = session("Lead", manager: true); lead.parentID = front.id; lead.coordinatorGoalID = goal.id
        goal.managerID = lead.id
        lead.activeTurn = "lead-turn"; lead.activity = "Running"
        func worker(_ title: String, provider: AgentProvider = .claude) -> Session { var w = session(title, provider: provider); w.parentID = lead.id; w.goalID = goal.id; return w }
        var busy = worker("Busy"); busy.activeTurn = "busy-turn"; busy.activity = "Running"
        let background = worker("Background")
        var waiting = worker("Waiting"); waiting.activeTurn = "wait-turn"; waiting.activity = "Running"
        let idle = worker("Idle")
        var codex = worker("Codex worker", provider: .codex); codex.activeTurn = "codex-turn"; codex.activity = "Running"
        var archived = worker("Archived"); archived.activeTurn = "stale"; archived.archived = true
        c.state.sessions = [front, lead, busy, background, waiting, idle, codex, archived]; c.state.goals = [goal]
        c.claudeBackgroundTasks[background.id] = ["npm test"]; c.claudeBackgroundTaskIDs[background.id] = ["task-1"]
        c.waitingSessionIDs = [waiting.id]
        try c.persist()
        return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "0.195.0"),
                     lead: lead.id, worker: busy.id, background: background.id, waiting: waiting.id, idle: idle.id, manager: front.id, codex: codex.id)
    }
    /// One raw request after hello, as a client that doesn't check features would send it.
    private func raw(_ s: Setup, _ method: String, _ params: String) async -> [String: Any]? {
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "tailscale", identity: "phone"))
        pipe.client.send(#"{"id":"1","method":"hello","params":{"protocols":[1]}}"#)
        _ = await pipe.client.receive()
        pipe.client.send(#"{"id":"2","method":"\#(method)","params":\#(params)}"#)
        while let reply = await pipe.client.receive() {
            if let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any], object["id"] as? String == "2" { return object }
        }
        return nil
    }
    private func connected(_ s: Setup, caller: HostCaller = .human(via: "tailscale", identity: "phone")) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: caller)
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        return client
    }

    func testRestartInfoListsWhatARestartInterrupts() async throws {
        let s = try fixture()
        let restarter = FakeRestarter(); s.service.restarter = restarter
        let client = try await connected(s)
        let supported = await client.supports(.hostRestart)
        XCTAssertTrue(supported)
        XCTAssertEqual(HostAPI.Method.hostRestartInfo.version, 1); XCTAssertEqual(HostAPI.Method.hostRestart.version, 1)
        let info = try await client.restartInfo()
        XCTAssertEqual(info?.running, "0.195.0 (build 1)"); XCTAssertEqual(info?.installed, "0.196.0 (build 2)")
        XCTAssertNil(info?.blocker)
        let agents = info?.agents ?? []
        XCTAssertEqual(Set(agents.map(\.sessionID)), [s.lead, s.worker, s.background, s.codex, s.manager],
                       "turns in progress and background tasks; not the agent only waiting for messages, the idle one or an archived one")
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.sessionID, $0) })
        XCTAssertEqual(byID[s.lead]?.role, "Lead of “Ship it”"); XCTAssertEqual(byID[s.lead]?.activity, "Working")
        XCTAssertEqual(byID[s.worker]?.role, "Worker on “Ship it”")
        XCTAssertEqual(byID[s.background]?.activity, "Background task: npm test")
        XCTAssertEqual(byID[s.manager]?.role, "Goal manager")
        // The fixture has no Codex connection, so a Codex agent's interruption can't be confirmed.
        XCTAssertNotNil(info?.warning)
        XCTAssertEqual(restarter.restarts, [], "asking changes nothing")

        // Only Claude agents: nothing to confirm with Codex.
        s.c.state.sessions.removeAll { $0.id == s.codex }
        let claudeOnly = try await client.restartInfo()
        XCTAssertNil(claudeOnly?.warning)

        restarter.versions.installed = nil; restarter.blocker = "ymux is already quitting"
        let blocked = try await client.restartInfo()
        XCTAssertNil(blocked?.installed); XCTAssertEqual(blocked?.blocker, "ymux is already quitting")
    }

    func testRestartRunsOnceAndAStaleRequestDoesNothing() async throws {
        let s = try fixture()
        let restarter = FakeRestarter(); s.service.restarter = restarter
        let client = try await connected(s)
        let result = try await client.restartHost()
        XCTAssertEqual(result.outcome, "restarting"); XCTAssertFalse(result.duplicate)
        XCTAssertEqual(restarter.restarts, ["phone"], "the caller's identity, for the log")
        // A second one while it restarts: refused with the reason.
        do { _ = try await client.restartHost(); XCTFail("already restarting") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "rejected"); XCTAssertEqual(failure.message, "ymux is already restarting") }
        let queued = await client.snapshot().queue
        XCTAssertEqual(queued, [], "a restart is never queued to be sent again")

        // A request meant for an earlier instance of the app (a resend after the restart) is a duplicate.
        let t = try fixture()
        let other = FakeRestarter(); t.service.restarter = other
        let stale = await raw(t, "host.restart", #"{"instanceID":"\#(UUID().uuidString)","requestID":"\#(UUID().uuidString)"}"#)?["result"] as? [String: Any]
        XCTAssertEqual(stale?["outcome"] as? String, "restarted"); XCTAssertEqual(stale?["duplicate"] as? Bool, true)
        XCTAssertEqual(other.restarts, [], "nothing restarted")
    }

    func testARefusedRestartChangesNothing() async throws {
        let s = try fixture()
        let restarter = FakeRestarter(); restarter.blocker = "This ymux isn't an installed app, so it can't start itself again"
        s.service.restarter = restarter
        let client = try await connected(s)
        do { _ = try await client.restartHost(); XCTFail("blocked") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "rejected"); XCTAssertEqual(failure.message, restarter.blocker) }
        XCTAssertEqual(restarter.restarts, [])
        restarter.blocker = nil; restarter.failure = YmuxError.message("Couldn't start the relauncher")
        do { _ = try await client.restartHost(); XCTFail("failed") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.message, "Couldn't start the relauncher") }
        XCTAssertEqual(restarter.restarts, [])
    }

    /// ymuxd, the probes and an older Mac have no restarter: the feature isn't listed, the
    /// client doesn't ask, and a direct call is refused.
    func testAHostWithoutARestarterDoesntOfferIt() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let supported = await client.supports(.hostRestart)
        XCTAssertFalse(supported)
        let info = try await client.restartInfo()
        XCTAssertNil(info)
        do { _ = try await client.restartHost(); XCTFail("not offered") } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "unknown_method") }
        let refused = await raw(s, "host.restartInfo", "{}")?["error"] as? [String: Any]
        XCTAssertEqual(refused?["code"] as? String, "rejected")
        let restart = await raw(s, "host.restart", #"{"instanceID":"\#(s.service.instanceID)","requestID":"\#(UUID().uuidString)"}"#)?["error"] as? [String: Any]
        XCTAssertEqual(restart?["code"] as? String, "rejected")

        // A Mac app whose restart is withheld (`/withhold`) looks the same to the client.
        let t = try fixture()
        t.service.restarter = FakeRestarter(); t.service.withheldFeatures = ["host.restart"]
        let older = try await connected(t)
        let olderSupported = await older.supports(.hostRestart)
        XCTAssertFalse(olderSupported)
    }
}
