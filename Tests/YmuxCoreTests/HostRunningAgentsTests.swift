import XCTest
@testable import YmuxCore
import YmuxProtocol

/// Mark as Done's question on the phone (#269): `goal.runningAgents` lists the goal's
/// lead and workers running now, as the Mac's sheet does, and `goal.setStatus` with
/// `stopAgents` stops them, over the wire through `HostClient`.
@MainActor final class HostRunningAgentsTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let service: HostService; let goal: Goal; let quiet: Goal; let lead: String, busy: String, idle: String, background: String, subWorker: String, chat: String }
    /// A goal with a Claude lead and workers: `busy` has a turn, `idle` none, `background`
    /// only background tasks, and a finished subgoal's `subWorker` a turn. A side chat with a
    /// turn isn't the goal's agent. `quiet` has nothing running.
    private func fixture() throws -> Setup {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-running-" + UUID().uuidString)
        roots.append(dir)
        let c = try Coordinator(directory: dir)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        func session(_ title: String, manager: Bool = false) -> Session {
            var s = Session(projectID: "meta", title: title, workspace: dir.path, manager: manager)
            s.threadID = title + "-thread"; s.activity = "Idle"
            s.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
            return s
        }
        let front = session("Front", manager: true)
        var goal = Goal(managerID: "", title: "Ship it")
        var subgoal = Goal(managerID: "", title: "Docs"); subgoal.parentGoalID = goal.id; subgoal.status = "done"
        var quiet = Goal(managerID: front.id, title: "Quiet")
        var lead = session("Lead", manager: true); lead.parentID = front.id; lead.coordinatorGoalID = goal.id
        goal.managerID = lead.id; subgoal.managerID = lead.id
        lead.activeTurn = "lead-turn"; lead.activity = "Running"
        func worker(_ title: String, on goalID: String) -> Session { var w = session(title); w.parentID = lead.id; w.goalID = goalID; return w }
        var busy = worker("Busy", on: goal.id); busy.activeTurn = "busy-turn"; busy.activity = "Running"
        let idle = worker("Idle", on: goal.id)
        let background = worker("Background", on: goal.id)
        var subWorker = worker("Docs writer", on: subgoal.id); subWorker.activeTurn = "sub-turn"; subWorker.activity = "Running"
        var chat = session("Side chat"); chat.sideChatGoalID = goal.id; chat.activeTurn = "chat-turn"; chat.activity = "Running"
        quiet.status = "active"
        c.state.sessions = [front, lead, busy, idle, background, subWorker, chat]; c.state.goals = [goal, subgoal, quiet]
        for s in c.state.sessions {
            c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date(); c.claudePlugins[s.id] = dir.appendingPathComponent("binding")
            c.embeddedAttachments.insert(s.id)
        }
        c.claudeBackgroundTasks[background.id] = ["npm test"]; c.claudeBackgroundTaskIDs[background.id] = ["task-1"]
        try c.persist()
        return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), goal: goal, quiet: quiet,
                     lead: lead.id, busy: busy.id, idle: idle.id, background: background.id, subWorker: subWorker.id, chat: chat.id)
    }
    private func connected(_ s: Setup) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        return client
    }
    private func outcome(_ client: HostClient, _ requestID: String) async throws -> HostClient.Outcome? {
        for _ in 0..<200 {
            if let outcome = await client.outcomes[requestID] { return outcome }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    func testTheGoalsRunningAgentsAsTheMacListsThem() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let supported = await client.supports(.goalRunningAgents)
        XCTAssertTrue(supported); XCTAssertEqual(HostAPI.Method.goalRunningAgents.version, 1)
        let agents = try await client.runningAgents(s.goal.id)
        XCTAssertEqual(Set(agents.map(\.sessionID)), [s.lead, s.busy, s.background, s.subWorker], "not the idle worker or the side chat")
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.sessionID, $0) })
        XCTAssertEqual(byID[s.lead]?.role, "Lead"); XCTAssertEqual(byID[s.lead]?.activity, "Working"); XCTAssertEqual(byID[s.lead]?.title, "Lead")
        XCTAssertEqual(byID[s.busy]?.role, "Worker")
        XCTAssertEqual(byID[s.background]?.activity, "Background task: npm test")
        XCTAssertEqual(byID[s.subWorker]?.role, "Worker of Docs")
        // The same words as the Mac's sheet.
        for agent in agents {
            let session = s.c.state.sessions.first { $0.id == agent.sessionID }!
            XCTAssertEqual(agent.role, s.c.view.runningAgentRole(session, finishing: s.goal.id))
            XCTAssertEqual(agent.activity, s.c.view.runningAgentActivity(session))
        }
        let none = try await client.runningAgents(s.quiet.id)
        XCTAssertEqual(none, [], "nothing running: no question")
        do { _ = try await client.runningAgents("nope"); XCTFail("an unknown goal") } catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
    }

    func testStopAgentsStopsThemAndWithoutItTheyFinish() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let stopID = UUID().uuidString
        await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "done", requestID: stopID, stopAgents: true)))
        guard case .done(let result)? = try await outcome(client, stopID) else { return XCTFail("no result") }
        XCTAssertEqual(result.outcome, "updated")
        XCTAssertEqual(s.c.state.goals?.first { $0.id == s.goal.id }?.status, "done")
        XCTAssertEqual(s.c.agentsBeingStopped, [s.lead, s.busy, s.background, s.subWorker])

        // Let Them Finish: done, nothing stopped.
        let t = try fixture()
        let other = try await connected(t)
        let finishID = UUID().uuidString
        await other.send(.setStatus(HostAPI.GoalStatusChange(goalID: t.goal.id, status: "done", requestID: finishID)))
        guard case .done? = try await outcome(other, finishID) else { return XCTFail("no result") }
        XCTAssertEqual(t.c.state.goals?.first { $0.id == t.goal.id }?.status, "done")
        XCTAssertEqual(t.c.agentsBeingStopped, [])
        let line = String(decoding: try HostJSON.encoder().encode(HostAPI.GoalStatusChange(goalID: "g", status: "done", requestID: "r")), as: UTF8.self)
        XCTAssertFalse(line.contains("stopAgents"), "an older host sees the request it always did")
    }

    /// A host that doesn't list the features (an older Mac): the client doesn't ask, so the
    /// phone marks done as before.
    func testAnOlderHostIsntAsked() async throws {
        let s = try fixture()
        s.service.withheldFeatures = ["goal.runningAgents", "goal.stopAgents"]
        let client = try await connected(s)
        let hello = await client.hello
        XCTAssertFalse(hello?.supports(.goalRunningAgents) ?? true); XCTAssertFalse(hello?.supports(.goalStopAgents) ?? true)
        XCTAssertTrue(hello?.supports(.goalSetStatus) ?? false, "the others stay")
        let agents = try await client.runningAgents(s.goal.id)
        XCTAssertEqual(agents, [], "not asked")
    }
}
