import XCTest
@testable import YmuxCore
import YmuxProtocol

/// Mark as Done while the goal's agents are running (#269): which agents count as
/// running, "Let them finish" (what marking done always did) and "Stop them too".
final class GoalCompletionAgentsTests: XCTestCase {
    struct Fixture {
        let c: Coordinator; let dir: URL; let goal: Goal; let subgoal: Goal
        let front: String, lead: String, busy: String, idle: String, background: String, subWorker: String, chat: String
    }
    /// A goal with a Claude lead and Claude workers: `busy` has a turn, `idle` has none,
    /// `background` has only background tasks; a finished subgoal's worker `subWorker` has
    /// a turn. The side chat and the goal manager also have turns, but they aren't the goal's agents.
    @MainActor private func fixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-finish-agents-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        func session(_ title: String, manager: Bool = false) -> Session {
            var s = Session(projectID: "meta", title: title, workspace: dir.path, manager: manager)
            s.threadID = title + "-thread"; s.activity = "Idle"
            s.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
            return s
        }
        var front = session("Front", manager: true); front.activeTurn = "front-turn"; front.activity = "Running"
        var goal = Goal(managerID: "", title: "Ship it")
        var subgoal = Goal(managerID: "", title: "Docs"); subgoal.parentGoalID = goal.id; subgoal.status = "done"
        var lead = session("Lead", manager: true); lead.parentID = front.id; lead.coordinatorGoalID = goal.id
        goal.managerID = lead.id; subgoal.managerID = lead.id
        lead.activeTurn = "lead-turn"; lead.activity = "Running"
        func worker(_ title: String, on goalID: String) -> Session { var w = session(title); w.parentID = lead.id; w.goalID = goalID; return w }
        var busy = worker("Busy", on: goal.id); busy.activeTurn = "busy-turn"; busy.activity = "Running"
        let idle = worker("Idle", on: goal.id)
        let background = worker("Background", on: goal.id)
        var subWorker = worker("Docs writer", on: subgoal.id); subWorker.activeTurn = "sub-turn"; subWorker.activity = "Running"
        var chat = session("Side chat"); chat.sideChatGoalID = goal.id; chat.activeTurn = "chat-turn"; chat.activity = "Running"
        c.state.sessions = [front, lead, busy, idle, background, subWorker, chat]; c.state.goals = [goal, subgoal]
        for s in c.state.sessions {
            c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date(); c.claudePlugins[s.id] = dir.appendingPathComponent("binding")
            c.embeddedAttachments.insert(s.id)
        }
        c.claudeBackgroundTasks[background.id] = ["npm test"]; c.claudeBackgroundTaskIDs[background.id] = ["task-1"]
        c.fakeTerminals.onStop = { [weak c] id in c?.claudeTerminalExited(id); c?.embeddedAttachments.remove(id) }
        try c.persist()
        return Fixture(c: c, dir: dir, goal: goal, subgoal: subgoal, front: front.id, lead: lead.id, busy: busy.id, idle: idle.id,
                       background: background.id, subWorker: subWorker.id, chat: chat.id)
    }
    @MainActor private func session(_ f: Fixture, _ id: String) -> Session { f.c.state.sessions.first { $0.id == id }! }
    /// Interrupt commands queued for the plugins, after letting stop tasks run.
    @MainActor private func interrupts(_ f: Fixture, wait: Int = 20) async throws -> Set<String> {
        for _ in 0..<wait {
            for s in f.c.state.sessions { f.c.claudeHeartbeats[s.id] = Date() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return Set(f.c.claudeCommands.filter { $0.value.contains { string($0["operation"]) == "interrupt" } }.keys)
    }
    /// What the plugin reports when a turn ends.
    @MainActor private func settle(_ f: Fixture, _ id: String, status: String = "interrupted") {
        let s = session(f, id)
        f.c.claudeCommands[id] = nil
        f.c.recordCompletion(sessionID: id, turn: ["id": s.activeTurn ?? "", "status": status, "items": []])
        if let i = f.c.state.sessions.firstIndex(where: { $0.id == id }) { f.c.state.sessions[i].activeTurn = nil; f.c.state.sessions[i].activity = "Idle" }
    }

    @MainActor func testRunningMeansATurnADispatchOrBackgroundTasksOfTheGoalsLeadAndWorkers() throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        XCTAssertEqual(Set(f.c.agentsRunning(finishing: f.goal.id).map(\.id)), [f.lead, f.busy, f.background, f.subWorker])
        XCTAssertEqual(f.c.view.runningAgentActivity(session(f, f.background)), "Background task: npm test")
        // A dispatch on its way counts locally, though nothing shows it yet.
        f.c.inFlight.insert(f.idle)
        XCTAssertTrue(f.c.agentsRunning(finishing: f.goal.id).contains { $0.id == f.idle })
        XCTAssertFalse(f.c.view.agentsRunning(finishing: f.goal.id).contains { $0.id == f.idle })
        f.c.inFlight.remove(f.idle)
        // Unknown with no turn isn't known to be running; a question for the user is.
        f.c.state.sessions[3].activity = "Unknown"
        XCTAssertFalse(f.c.agentsRunning(finishing: f.goal.id).contains { $0.id == f.idle })
        f.c.state.sessions[3].activity = "Idle"
        f.c.attention = [Attention(id: "q", wireID: "q", method: "claude/requestUserInput", params: [:], sessionID: f.idle, generation: 0)]
        XCTAssertEqual(f.c.view.runningAgentActivity(session(f, f.idle)), "Waiting for your answer")
        XCTAssertTrue(f.c.agentsRunning(finishing: f.goal.id).contains { $0.id == f.idle })
        // The subgoal's own question lists only its agents.
        XCTAssertEqual(f.c.agentsRunning(finishing: f.subgoal.id).map(\.id), [f.subWorker])
    }

    @MainActor func testNothingRunningNeedsNoQuestionAndMarkDoneIsUnchanged() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        for id in [f.lead, f.busy, f.subWorker] { settle(f, id, status: "completed") }
        f.c.claudeBackgroundTasks = [:]; f.c.claudeBackgroundTaskIDs = [:]
        XCTAssertEqual(f.c.agentsRunning(finishing: f.goal.id).map(\.id), [])
        XCTAssertEqual(try f.c.markGoalDone(f.goal.id, stopAgents: false), [])
        XCTAssertEqual(f.c.state.goals?.first?.status, "done")
        for id in [f.busy, f.idle, f.background] { XCTAssertTrue(session(f, id).archived, "Idle workers retire at once") }
        XCTAssertFalse(f.c.embeddedAttachments.contains(f.lead), "The idle lead's terminal is parked")
        XCTAssertTrue(session(f, f.lead).archived)
        let stopped = try await interrupts(f)
        XCTAssertEqual(stopped, [])
    }

    @MainActor func testLetThemFinishLeavesThemRunningAndRetiresEachOnceItSettles() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        XCTAssertEqual(try f.c.markGoalDone(f.goal.id, stopAgents: false), [])
        XCTAssertEqual(f.c.state.goals?.first?.status, "done")
        XCTAssertTrue(session(f, f.idle).archived)
        let stopped = try await interrupts(f)
        XCTAssertEqual(stopped, [], "Nothing is interrupted")
        XCTAssertFalse(session(f, f.busy).archived); XCTAssertEqual(session(f, f.busy).activeTurn, "busy-turn")
        XCTAssertTrue(f.c.embeddedAttachments.contains(f.lead))
        // Background tasks keep their agent open until they end.
        XCTAssertFalse(session(f, f.background).archived); XCTAssertTrue(f.c.embeddedAttachments.contains(f.background))
        settle(f, f.busy, status: "completed"); settle(f, f.lead, status: "completed")
        try f.c.reconcileGoals(); f.c.parkSettledTerminals()
        XCTAssertTrue(session(f, f.busy).archived, "A worker that finishes later retires as before")
        XCTAssertFalse(f.c.embeddedAttachments.contains(f.lead), "The lead's terminal closes once it settles")
        XCTAssertFalse(session(f, f.background).archived)
        f.c.finishClaudeBackgroundTask(f.background, taskID: "task-1")
        try f.c.reconcileGoals()
        XCTAssertTrue(session(f, f.background).archived)
    }

    @MainActor func testStopThemTooInterruptsExactlyTheRunningAgentsThenCleanupRetiresThem() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let receipts = f.c.state.receipts.count
        let stopping = try f.c.markGoalDone(f.goal.id, stopAgents: true)
        XCTAssertEqual(Set(stopping), [f.lead, f.busy, f.background, f.subWorker])
        XCTAssertEqual(f.c.state.goals?.first?.status, "done")
        let stopped = try await interrupts(f)
        XCTAssertEqual(stopped, [f.lead, f.busy, f.subWorker], "Each agent with a turn is interrupted; nothing else is")
        XCTAssertTrue(session(f, f.background).archived, "An agent with only background tasks is closed, which ends them")
        XCTAssertTrue(session(f, f.idle).archived)
        // Interrupting is the only thing done to them: they settle as usual, and cleanup follows.
        XCTAssertFalse(session(f, f.busy).archived)
        for id in [f.lead, f.busy, f.subWorker] { settle(f, id) }
        try f.c.reconcileGoals(); f.c.parkSettledTerminals()
        XCTAssertTrue(session(f, f.busy).archived)
        XCTAssertFalse(f.c.embeddedAttachments.contains(f.lead)); XCTAssertTrue(session(f, f.lead).archived, "The interrupted lead is archived after settling")
        XCTAssertFalse(f.c.embeddedAttachments.contains(f.subWorker), "The finished subgoal's worker is parked")
        XCTAssertEqual(f.c.goalAgentStops, [:])
        // The interrupted lead gets no new turn for the done goal: no review, no mail.
        XCTAssertEqual(f.c.state.goals?.first?.reviewState, "none")
        XCTAssertNotNil(f.c.idleMailHold(f.lead))
        await f.c.deliverIdleMail(now: Date().addingTimeInterval(60))
        try await f.c.deliverGoalReviews()
        XCTAssertEqual(f.c.state.receipts.count, receipts)
        XCTAssertNil(f.c.claudeCommands[f.lead]?.first { string($0["operation"]) == "prompt" })
        XCTAssertNil(f.c.claudeCommands[f.front], "The goal manager isn't the goal's agent")
        XCTAssertNil(f.c.claudeCommands[f.chat], "Nor is its side chat")
    }

    @MainActor func testAStopReachesADispatchThatWasOnItsWayOnceAndReopeningCancelsIt() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        f.c.inFlight.insert(f.idle)
        XCTAssertTrue(try f.c.markGoalDone(f.goal.id, stopAgents: true).contains(f.idle))
        var stopped = try await interrupts(f)
        XCTAssertFalse(stopped.contains(f.idle), "No turn to interrupt yet")
        // The dispatch lands.
        f.c.inFlight.remove(f.idle); f.c.state.sessions[3].activeTurn = "late-turn"; f.c.state.sessions[3].activity = "Running"
        f.c.parkSettledTerminals()
        stopped = try await interrupts(f)
        XCTAssertTrue(stopped.contains(f.idle))
        f.c.parkSettledTerminals(); f.c.parkSettledTerminals()
        _ = try await interrupts(f)
        XCTAssertEqual(f.c.claudeCommands[f.idle]?.filter { string($0["operation"]) == "interrupt" }.count, 1, "Each turn is interrupted once")

        // Reopening before the next turn starts cancels the stop.
        let g = try fixture(); defer { try? FileManager.default.removeItem(at: g.dir) }
        g.c.inFlight.insert(g.idle)
        try g.c.markGoalDone(g.goal.id, stopAgents: true)
        try g.c.setGoalStatus(g.goal.id, status: "active")
        XCTAssertEqual(g.c.goalAgentStops, [:])
        g.c.inFlight.remove(g.idle); g.c.state.sessions[3].activeTurn = "new-turn"; g.c.state.sessions[3].activity = "Running"
        g.c.parkSettledTerminals()
        stopped = try await interrupts(g)
        XCTAssertFalse(stopped.contains(g.idle))
    }

    @MainActor func testAGoalThatCantBeDoneStopsNothing() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        f.c.state.goals?[1].status = "active"
        XCTAssertThrowsError(try f.c.markGoalDone(f.goal.id, stopAgents: true))
        XCTAssertEqual(f.c.state.goals?.first?.status, "active")
        let stopped = try await interrupts(f)
        XCTAssertEqual(stopped, [])
        XCTAssertEqual(f.c.goalAgentStops, [:])
    }

    /// The host API's `stopAgents` (feature `goal.stopAgents`), for the phone.
    @MainActor func testTheHostAPIStopsTheAgentsWhenAsked() async throws {
        let f = try fixture(); defer { try? FileManager.default.removeItem(at: f.dir) }
        let service = HostService(model: f.c, ymuxVersion: "test")
        XCTAssertTrue(service.features.contains(HostAPI.Feature.goalStopAgents.rawValue))
        let result = try service.setStatus(HostAPI.GoalStatusChange(goalID: f.goal.id, status: "done", requestID: UUID().uuidString, stopAgents: true))
        XCTAssertEqual(result.outcome, "updated")
        let stopped = try await interrupts(f)
        XCTAssertEqual(stopped, [f.lead, f.busy, f.subWorker])
    }
}
