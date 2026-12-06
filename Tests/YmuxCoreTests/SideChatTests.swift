import XCTest
@testable import YmuxCore

final class SideChatTests: XCTestCase {
    /// A goal in project "app" owned by the front manager, with one worker.
    @MainActor private func fixture(_ dir: URL) throws -> (Coordinator, Goal, Session) {
        let root = dir.appendingPathComponent("projects")
        for name in ["app", "misc"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.path; c.discoverProjects()
        c.state.settings.modelCatalog = [ModelCapability(provider: .codex, model: "gpt-small", name: "GPT small", efforts: ["low", "high"], defaultEffort: "low", isDefault: true)]
        let app = try XCTUnwrap(c.projects.first { $0.name == "app" })
        var front = Session(projectID: app.id, title: "Front", workspace: app.path, manager: true); front.threadID = "front-thread"; front.standalone = false
        c.state.sessions = [front]
        let goal = try c.updateGoal(managerID: front.id, args: ["title": "Ship sync", "detail": "Make sync reliable.", "project_ids": [app.id], "human_actions": ["Pick a retry limit"]])
        var worker = Session(projectID: app.id, title: "Worker", workspace: app.path); worker.parentID = front.id; worker.goalID = goal.id; worker.threadID = "worker-thread"; worker.standalone = false
        c.state.sessions.append(worker)
        try c.persist("fixture")
        return (c, goal, worker)
    }

    @MainActor func testSideChatIsReusedPerGoalAndStaysOutOfTheGoal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, goal, worker) = try fixture(dir)
        let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        let phase = c.phase(of: goal), canvas = Set(c.goalCanvasSessions(goal.id).map(\.id)), workers = c.goalWorkers(goal.id).map(\.id)

        c.state.settings.sideChatModel = ModelChoice(provider: .codex, model: "gpt-small", effort: "high")
        c.ui.selectGoal(goal.id)
        let id = try await c.ui.openSideChat(goal.id)
        let chat = try XCTUnwrap(c.sideChat(goal.id))
        XCTAssertEqual(chat.id, id); XCTAssertTrue(chat.isStandalone); XCTAssertTrue(chat.isSideChat)
        XCTAssertEqual(chat.projectID, goal.projectIDs?.first); XCTAssertEqual(chat.modelChoice?.effort, "high")
        XCTAssertNil(chat.goalID); XCTAssertNil(chat.parentID)
        XCTAssertTrue(chat.sideChatOrientation?.contains("Pick a retry limit") == true)
        XCTAssertEqual(c.ui.selectedID, id); XCTAssertEqual(c.ui.selectedGoalID, goal.id, "Opening the side chat keeps its goal selected")

        // The goal's team, canvas and phase don't change.
        XCTAssertEqual(c.phase(of: c.state.goals!.first { $0.id == goal.id }!), phase)
        XCTAssertEqual(Set(c.goalCanvasSessions(goal.id).map(\.id)), canvas)
        XCTAssertEqual(c.goalWorkers(goal.id).map(\.id), workers)
        XCTAssertFalse(c.sessionsVisibleTo(c.state.sessions[0]).contains { $0.id == id })

        let again = try await c.ui.openSideChat(goal.id)
        XCTAssertEqual(again, id)
        let second = try await c.ui.openSideChat(goal.id, fresh: true)
        XCTAssertNotEqual(second, id)
        XCTAssertEqual(c.sideChats(goal.id).map(\.id), [id, second]); XCTAssertEqual(c.sideChat(goal.id)?.title, "Side chat 2")

        // Leaving the goal and coming back reopens the side chat that was showing.
        c.ui.openConversation(id)
        var other = Goal(managerID: c.state.sessions[0].id, title: "Other"); other.status = "active"
        c.state.goals?.append(other)
        c.ui.selectGoal(other.id)
        XCTAssertNotEqual(c.ui.selectedID, id)
        c.ui.selectGoal(goal.id)
        XCTAssertEqual(c.ui.selectedID, id); XCTAssertEqual(c.ui.selectedGoalID, goal.id)
        c.ui.openConversation(worker.id); c.ui.selectGoal(other.id); c.ui.selectGoal(goal.id)
        XCTAssertNotEqual(c.ui.selectedID, id, "Only a side chat that was showing is restored")

        // Side chats are put away with a finished goal and come back when it's reopened.
        try c.setGoalStatus(goal.id, status: "done")
        XCTAssertTrue(c.sideChats(goal.id).isEmpty)
        do { _ = try await c.ui.openSideChat(goal.id); XCTFail("A done goal has no side chat") } catch {}
        try c.setGoalStatus(goal.id, status: "active")
        XCTAssertEqual(c.sideChats(goal.id).map(\.id), [id, second])

        // A model chosen in the side chat becomes the default for the next one.
        let i = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == second })
        c.state.sessions[i].modelChoice = ModelChoice(provider: .codex, model: "gpt-small", effort: "low")
        c.rememberSideChatModel(second)
        XCTAssertEqual(c.state.settings.sideChatModel?.effort, "low")
    }

    @MainActor func testToolsAndInstructionsSurviveClear() throws {
        var chat = Session(projectID: "p", title: "Side chat", workspace: "/tmp"); chat.standalone = true
        chat.sideChatGoalID = "goal-1"; chat.sideChatOrientation = "Title: Ship sync"; chat.threadID = "current"
        let names = ["ymux_read_goal", "ymux_read_goal_ledger", "ymux_draft_discussion_note", "ymux_hand_off_to_lead"]
        let start = Coordinator.startParameters(chat)
        XCTAssertEqual((start["dynamicTools"] as? [Object])?.map { string($0["name"]) }, names)
        XCTAssertTrue(string(start["developerInstructions"]).contains("goal-1"))
        XCTAssertTrue(string(start["developerInstructions"]).contains("Title: Ship sync"))
        XCTAssertNotNil(Coordinator.resumeParameters(chat)["developerInstructions"])
        let reset = try Coordinator.terminalStartParameters(chat, requested: ["dynamicTools": [], "developerInstructions": "Other"], model: "", effective: ["approvalPolicy": "on-request"])
        XCTAssertEqual((reset["dynamicTools"] as? [Object])?.map { string($0["name"]) }, names)
        XCTAssertEqual(string(reset["developerInstructions"]), Coordinator.sideChatInstructions(chat))
    }

    @MainActor func testReadsOnlyItsGoalAndSendsBackOnlyWhenAsked() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, goal, _) = try fixture(dir)
        let other = try c.updateGoal(managerID: c.state.sessions[0].id, args: ["title": "Unrelated"])
        var chat = Session(projectID: goal.projectIDs![0], title: "Side chat", workspace: "/tmp"); chat.standalone = true
        chat.sideChatGoalID = goal.id; chat.threadID = "side"
        c.state.sessions.append(chat)
        func call(_ tool: String, _ args: Object, _ n: Int) async -> Object {
            await c.executeTool(id: n, params: ["threadId": "side", "callId": "side-\(n)", "tool": tool, "arguments": args])
        }

        var response = await call("ymux_read_goal", [:], 1)
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response)); XCTAssertTrue(jsonText(response).contains("Ship sync"))
        response = await call("ymux_read_goal_ledger", ["goal_id": goal.id], 2)
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response))
        response = await call("ymux_read_goal", ["goal_id": other.id], 3)
        XCTAssertEqual(response["success"] as? Bool, false)
        for (n, tool) in ["ymux_list_goals", "ymux_update_goal", "ymux_send_message", "ymux_hand_off_to_manager"].enumerated() {
            response = await call(tool, ["goal_id": goal.id, "title": "x"], 10 + n)
            XCTAssertEqual(response["success"] as? Bool, false, tool)
        }

        // A drafted note waits for the user; nothing reaches the discussion or the lead.
        let entries = c.goalLedger(goal.id).count, mail = c.state.supervisorUpdates?.count ?? 0
        response = await call("ymux_draft_discussion_note", ["note": "Retry limit: 5, per the vendor docs."], 20)
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response))
        XCTAssertEqual(c.state.sessions.last?.sideChatDraft, "Retry limit: 5, per the vendor docs.")
        XCTAssertEqual(c.goalLedger(goal.id).count, entries)

        // Posting adds the user's edited note without notifying the lead.
        try c.postSideChatDraft(chat.id, text: "Retry limit: 5.")
        let note = try XCTUnwrap(c.goalLedger(goal.id).last)
        XCTAssertEqual(note.kind, "note"); XCTAssertEqual(note.authorID, "human"); XCTAssertEqual(note.body, "Retry limit: 5.")
        XCTAssertTrue(note.canModify); XCTAssertTrue(note.canDelete)
        XCTAssertNil(c.state.sessions.last?.sideChatDraft)
        XCTAssertEqual(c.state.supervisorUpdates?.count ?? 0, mail)
        _ = await call("ymux_draft_discussion_note", ["note": "Discard me"], 21)
        c.discardSideChatDraft(chat.id)
        XCTAssertNil(c.state.sessions.last?.sideChatDraft)

        // Handing to the lead posts the message as the user's and delivers it.
        response = await call("ymux_hand_off_to_lead", ["message": "Please set the retry limit to 5."], 30)
        XCTAssertEqual(response["success"] as? Bool, true, jsonText(response))
        let reply = try XCTUnwrap(c.goalLedger(goal.id).last)
        XCTAssertEqual(reply.kind, "reply"); XCTAssertTrue(reply.body.contains("Please set the retry limit to 5."))
        let delivered = try XCTUnwrap(c.state.supervisorUpdates?.last)
        XCTAssertEqual(delivered.managerID, goal.managerID); XCTAssertEqual(delivered.goalID, goal.id)
        XCTAssertTrue(delivered.detail.contains("side chat"))
    }
    /// #128: archiving the open side chat shows the goal's lead rather than leaving no session picker.
    @MainActor func testArchivingSelectedSideChatSelectsTheGoalLead() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (c, goal, worker) = try fixture(dir)
        let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        c.ui.selectGoal(goal.id)
        let chat = try await c.ui.openSideChat(goal.id)
        XCTAssertEqual(c.ui.selectedID, chat)
        try c.archiveSettledSession(chat)
        XCTAssertEqual(c.ui.selectedID, goal.managerID)
        XCTAssertEqual(c.ui.selectedGoalID, goal.id, "The goal stays open")
        // Archiving a session that isn't shown leaves the selection alone.
        c.ui.selectedID = worker.id
        let other = try await c.ui.openSideChat(goal.id, fresh: true)
        c.ui.selectedID = worker.id
        try c.archiveSettledSession(other)
        XCTAssertEqual(c.ui.selectedID, worker.id)
    }
}
