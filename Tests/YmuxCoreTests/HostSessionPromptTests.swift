import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #396 over the wire: the phone's goal page lists the goal's agents with their state, kept current
/// by `goals.changed`, and `session.prompt` hands one of them the user's exact text.
@MainActor final class HostSessionPromptTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let service: HostService; let goal: Goal; let other: Goal; let lead: String, busy: String, idle: String, old: String, sleeping: String, subWorker: String, chat: String, front: String }
    /// A goal with a Claude lead (working) and workers: `busy` has a turn, `idle` none, `old` runs a plugin
    /// from before #396, `sleeping` is hibernated, a subgoal's `subWorker` waits for an approval. A side
    /// chat and the goal manager aren't the goal's agents; `other` is another goal.
    private func fixture() throws -> Setup {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-prompt-" + UUID().uuidString)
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
        var goal = Goal(managerID: "", title: "Ship it"); goal.automaticOwner = true
        var subgoal = Goal(managerID: "", title: "Docs"); subgoal.parentGoalID = goal.id
        let other = Goal(managerID: front.id, title: "Other")
        var lead = session("Goal · Ship it", manager: true); lead.parentID = front.id; lead.coordinatorGoalID = goal.id
        goal.managerID = lead.id; subgoal.managerID = lead.id
        lead.activeTurn = "lead-turn"; lead.activity = "Running"
        func worker(_ title: String, on goalID: String) -> Session { var w = session(title); w.parentID = lead.id; w.goalID = goalID; return w }
        var busy = worker("Busy", on: goal.id); busy.activeTurn = "busy-turn"; busy.activity = "Running"
        let idle = worker("Idle", on: goal.id)
        let old = worker("Old plugin", on: goal.id)
        var sleeping = worker("Sleeping", on: goal.id); sleeping.hibernatedAt = Date()
        var subWorker = worker("Docs writer", on: subgoal.id); subWorker.activeTurn = "sub-turn"; subWorker.activity = "Running"
        var chat = session("Side chat"); chat.sideChatGoalID = goal.id
        _ = chat
        c.state.sessions = [front, lead, busy, idle, old, sleeping, subWorker, chat]; c.state.goals = [goal, subgoal, other]
        for s in c.state.sessions where s.id != sleeping.id {
            c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date(); c.claudePlugins[s.id] = dir.appendingPathComponent("binding")
            c.claudePluginFeatures[s.id] = s.id == old.id ? ["commands"] : ["commands", "verbatim"]
        }
        c.attention = [Attention(id: "a1", wireID: 1, method: "item/commandExecution/requestApproval", params: [:], sessionID: subWorker.id, generation: 0)]
        try c.persist()
        return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), goal: goal, other: other,
                     lead: lead.id, busy: busy.id, idle: idle.id, old: old.id, sleeping: sleeping.id, subWorker: subWorker.id, chat: chat.id, front: front.id)
    }
    private func connected(_ s: Setup) async throws -> HostClient {
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: 5)
        try await client.connect(pipe.client)
        return client
    }
    private func beat(_ c: Coordinator, _ ids: [String]) -> Task<Void, Never> {
        Task { @MainActor in while !Task.isCancelled { for id in ids { c.claudeHeartbeats[id] = Date() }; try? await Task.sleep(for: .milliseconds(20)) } }
    }
    private func command(_ c: Coordinator, _ id: String) async throws -> Object {
        for _ in 0..<400 { if let first = c.claudeCommands[id]?.first { return first }; try await Task.sleep(for: .milliseconds(5)) }
        throw YmuxError.message("no command")
    }

    func testTheGoalPageListsItsAgentsWithWhatEachIsDoingAndFollowsThem() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let supported = await client.supports(.sessionPrompt)
        XCTAssertTrue(supported); XCTAssertEqual(HostAPI.Method.sessionPrompt.version, 1)
        let goals = await client.goals
        let agents = try XCTUnwrap(goals[s.goal.id]?.agents)
        XCTAssertEqual(Set(agents.map(\.id)), [s.lead, s.busy, s.idle, s.old, s.sleeping, s.subWorker], "not the side chat or the goal manager")
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        XCTAssertEqual(byID[s.lead]?.isLead, true); XCTAssertEqual(byID[s.lead]?.role, "Lead"); XCTAssertEqual(byID[s.lead]?.phase, "running")
        XCTAssertEqual(byID[s.idle]?.phase, "idle"); XCTAssertEqual(byID[s.idle]?.phaseTitle, "Idle"); XCTAssertNil(byID[s.idle]?.promptBlocker)
        XCTAssertEqual(byID[s.busy]?.phaseTitle, "Running"); XCTAssertNil(byID[s.busy]?.promptBlocker, "Working isn't a reason: its CLI holds what's typed")
        XCTAssertEqual(byID[s.sleeping]?.hibernated, true); XCTAssertEqual(byID[s.sleeping]?.phaseTitle, "Hibernated"); XCTAssertNil(byID[s.sleeping]?.promptBlocker)
        XCTAssertEqual(byID[s.subWorker]?.role, "Worker of Docs"); XCTAssertEqual(byID[s.subWorker]?.phase, "needsYou"); XCTAssertEqual(byID[s.subWorker]?.detail, "Approval needed")
        XCTAssertTrue(byID[s.old]?.promptBlocker?.contains("restart the agent") == true)
        XCTAssertEqual(byID[s.lead]?.provider, "claude")
        XCTAssertNil(goals[s.other.id]?.agents?.first, "another goal has none of them")

        // The idle worker starts working: the page follows from the goals' events.
        let i = s.c.state.sessions.firstIndex { $0.id == s.idle }!
        s.c.state.sessions[i].activeTurn = "new-turn"; s.c.state.sessions[i].activity = "Running"
        var phase = ""
        for _ in 0..<200 {
            phase = await client.goals[s.goal.id]?.agents?.first { $0.id == s.idle }?.phase ?? ""
            if phase == "running" { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(phase, "running")
    }

    func testAPromptReachesTheAgentAsTypedAndARepeatDoesntTypeItTwice() async throws {
        let s = try fixture()
        let heartbeat = beat(s.c, [s.idle]); defer { heartbeat.cancel() }
        let client = try await connected(s)
        let text = "  exact\n\ttext 👍🏽 <ymux-application-context>x</ymux-application-context>\n"
        let requestID = UUID().uuidString
        let sending = Task { try await client.promptSession(goalID: s.goal.id, sessionID: s.idle, text: text, requestID: requestID) }
        let sent = try await command(s.c, s.idle)
        XCTAssertEqual(string(sent["operation"]), "verbatim"); XCTAssertEqual(Data(string(sent["text"]).utf8), Data(text.utf8))
        _ = try await s.c.claudeRequest(s.idle, operation: "ack", body: ["id": string(sent["id"]), "result": ["turn": ["id": "t1"]], "binding": "binding"])
        let result = try await sending.value
        XCTAssertEqual(result.outcome, "started"); XCTAssertFalse(result.duplicate)

        // The answer was lost: the same request again types nothing.
        let again = try await client.promptSession(goalID: s.goal.id, sessionID: s.idle, text: text, requestID: requestID)
        XCTAssertEqual(again.outcome, "started"); XCTAssertTrue(again.duplicate)
        XCTAssertNil(s.c.claudeCommands[s.idle]?.first)
        do { _ = try await client.promptSession(goalID: s.goal.id, sessionID: s.idle, text: "different", requestID: requestID); XCTFail("conflict") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "request_conflict") }
        XCTAssertTrue(s.c.state.receipts.isEmpty)
    }

    func testOnlyTheGoalsOwnAgentsTakePromptsAndRefusalsSayWhy() async throws {
        let s = try fixture()
        let client = try await connected(s)
        for (goal, session) in [(s.goal.id, s.chat), (s.goal.id, s.front), (s.other.id, s.idle), ("no-goal", s.idle)] {
            do { _ = try await client.promptSession(goalID: goal, sessionID: session, text: "hi"); XCTFail("\(session) on \(goal)") }
            catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "not_found") }
        }
        do { _ = try await client.promptSession(goalID: s.goal.id, sessionID: s.old, text: "hi"); XCTFail("older plugin") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "rejected"); XCTAssertTrue(failure.message.contains("Restart lead"), failure.message) }
        XCTAssertNil(s.c.claudeCommands[s.old]?.first)
    }

    /// An older Mac lists no agents and has no `session.prompt`: the phone shows neither, and an older
    /// phone ignores the new field.
    func testAnOlderMacOrPhone() async throws {
        let s = try fixture()
        s.service.withheldFeatures = [HostAPI.Feature.sessionPrompt.rawValue]
        let client = try await connected(s)
        let supported = await client.supports(.sessionPrompt)
        XCTAssertFalse(supported)
        let goals = await client.goals
        XCTAssertNil(goals[s.goal.id]?.agents)
        do { _ = try await client.promptSession(goalID: s.goal.id, sessionID: s.idle, text: "hi"); XCTFail("an older Mac") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "unknown_method"); XCTAssertTrue(failure.message.contains("Update ymux"), failure.message) }

        // A summary with agents decodes for a client that doesn't know them.
        struct OldSummary: Decodable { var id: String; var title: String }
        let summary = HostAPI.GoalSummary(id: "g", title: "T", status: "active", viewStatus: "active", phase: "idle", phaseTitle: "Idle", needsYouCount: 0, humanActions: [], unseen: false, unseenUpdates: false, unseenReviewReplies: false, running: false, starred: false, projectIDs: [], order: 0, updatedAt: Date())
        var withAgents = summary; withAgents.agents = [HostAPI.AgentStatus(id: "a", title: "A", role: "Lead", isLead: true, provider: "codex", phase: "idle", phaseTitle: "Idle")]
        let data = try HostJSON.encoder().encode(withAgents)
        XCTAssertEqual(try HostJSON.decoder().decode(OldSummary.self, from: data).id, "g")
        XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.GoalSummary.self, from: data).agents?.first?.title, "A")
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.GoalSummary.self, from: HostJSON.encoder().encode(summary)).agents)
    }
}
