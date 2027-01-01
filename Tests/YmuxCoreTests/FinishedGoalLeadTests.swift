import XCTest
import CSQLite
@testable import YmuxCore

/// Closing parks a lead as history without retiring its goal binding (#551).
@MainActor final class FinishedGoalLeadTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-finished-lead-" + UUID().uuidString)
    private var database: URL { root.appendingPathComponent("ymux.sqlite") }

    private func workspace(done: Int = 0, open: Int = 1) -> Snapshot {
        var state = Snapshot()
        var front = Session(projectID: root.path, title: "Goal manager", workspace: root.path, manager: true)
        front.threadID = "front"
        state.sessions = [front]
        for index in 0..<(done + open) {
            var s = Session(projectID: root.path, title: "Lead \(index)", workspace: root.path, manager: true, readOnly: true)
            s.threadID = "thread-\(index)"; s.parentID = front.id; s.coordinatorGeneration = 2
            s.reportedTurnID = "prior"; s.reportedTurnStatus = "completed"; s.latestOutput = "Final answer"
            var g = Goal(managerID: s.id, title: "Goal \(index)")
            g.projectIDs = [root.path]; g.automaticOwner = true; g.originManagerID = front.id; g.coordinatorGeneration = 2
            g.ledgerDirectory = root.appendingPathComponent("_ymux/goals").path
            g.ledgerEntries = [GoalLedgerEntry(author: "lead", authorID: s.id, kind: "message", body: "Result")]
            g.status = index < done ? "done" : "active"
            s.coordinatorGoalID = g.id
            state.sessions.append(s)
            state.goals?.append(g)
        }
        return state
    }

    private func call(_ c: Coordinator, _ thread: String, _ tool: String, _ args: Object = [:]) async throws -> Object {
        let reply = await c.executeTool(id: tool, params: ["threadId": thread, "callId": UUID().uuidString, "tool": tool, "arguments": args])
        let text = string((reply["contentItems"] as? [Object])?.first?["text"])
        XCTAssertEqual(reply["success"] as? Bool, true, text)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
    }

    func testDonePageAndSideGoalKeepTheBoundLeadAndHistory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        c.state = workspace(open: 2)
        let source = c.state.goals![0], target = c.state.goals![1], lead = c.state.sessions[2]
        c.state.goals![1].spunOffFrom = source.id
        c.state.goals![1].artifacts = [GoalArtifact(title: "Report", url: "https://example.com/result")]
        var old = lead; old.id = "old"; old.threadID = "earlier"; old.coordinatorGeneration = 1
        var chat = Session(projectID: root.path, title: "Side chat", workspace: root.path)
        chat.standalone = true; chat.sideChatGoalID = target.id; chat.threadID = "chat"
        c.state.sessions += [old, chat]
        try c.setGoalStatus(target.id, status: "done")
        let done = try XCTUnwrap(c.view.goal(target.id))
        XCTAssertNil(c.goalOwner(done))
        XCTAssertEqual(c.view.formerLeads(target.id).map(\.id), [old.id])
        XCTAssertEqual(c.goalCanvasSessions(target.id).map(\.id), [lead.id])
        XCTAssertEqual(c.goalCanvasSessions(target.id).first?.latestOutput, lead.latestOutput)
        let ui = WorkspaceUIState(model: c)
        ui.selectGoal(target.id)
        c.tellClients(.connected)
        XCTAssertEqual(ui.selectedGoalID, target.id)
        XCTAssertEqual(ui.shownAgent(inGoal: target.id)?.id, lead.id)
        XCTAssertFalse(c.view.session(chat.id)!.archived)
        XCTAssertEqual(c.goalLedger(target.id).first?.body, "Result")
        let service = HostService(model: c, ymuxVersion: "fixture")
        let page = try service.goalDetail(target.id).goal
        XCTAssertEqual(page.summary.lead?.sessionID, lead.id)
        XCTAssertEqual(page.sessions.first?.phase, "archived")
        XCTAssertEqual(page.sessions.first?.isLead, true)
        XCTAssertEqual(page.artifacts.first?.title, "Report")
        let read = try await call(c, "thread-0", "ymux_read_goal", ["goal_id": target.id])
        XCTAssertEqual(read["owner_session_id"] as? String, lead.id)
        XCTAssertEqual(read["artifact_count"] as? Int, 1)
        let list = try await call(c, "front", "ymux_list_sessions")
        XCTAssertEqual((list["sessions"] as? [Object])?.count, 2)
        XCTAssertEqual(list["archived_not_listed"] as? Int, 2)
        let history = try await call(c, "front", "ymux_list_sessions", ["goal_id": target.id, "include_archived": true])
        XCTAssertEqual(Set((history["sessions"] as? [Object] ?? []).map { string($0["id"]) }), [old.id, lead.id])
        let reopened = try await call(c, "thread-0", "ymux_reopen_goal", ["goal_id": target.id, "message": "Follow up"])
        XCTAssertEqual(reopened["recipient_session_id"] as? String, lead.id)
        XCTAssertTrue(c.view.session(old.id)!.archived)
        XCTAssertEqual(c.goalOwner(c.state.goals![1])?.threadID, lead.threadID)
        XCTAssertEqual(c.view.sideChats(target.id).map(\.id), [chat.id])
    }

    func testLeadCanFinishItsOwnBackgroundGoalOrSubgoalWithoutInterruptingTheTurn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for background in [true, false] {
            let c = try Coordinator(directory: root.appendingPathComponent(String(background)))
            c.state = workspace(open: 2)
            let parent = c.state.goals![0], goal = c.state.goals![1], lead = c.state.sessions[2]
            if background { c.state.goals![1].background = true }
            else { c.state.goals![1].parentGoalID = parent.id; c.state.goals![1].requiresHumanCompletion = false }
            c.state.sessions[2].activeTurn = "closing"; c.state.sessions[2].activity = "Running"
            c.embeddedAttachments.insert(lead.id)
            var stopped: [String] = []
            c.fakeTerminals.onStop = { [weak c] id in stopped.append(id); c?.terminalEnded(id, exit: nil) }
            let result = try await call(c, lead.threadID, "ymux_update_goal", ["goal_id": goal.id, "expected_revision": goal.revision,
                "ledger_message": "Finished", "completion_evidence": "Verified", "status": "done"])
            XCTAssertEqual(result["status"] as? String, "done")
            c.parkSettledTerminals()
            XCTAssertTrue(stopped.isEmpty); XCTAssertFalse(c.state.sessions[2].archived)
            XCTAssertEqual(c.state.sessions[2].activeTurn, "closing")
            let list = try await call(c, "front", "ymux_list_sessions", ["goal_id": goal.id])
            XCTAssertEqual((list["sessions"] as? [Object])?.count, 1)
            c.client.onNotification?("turn/completed", ["threadId": lead.threadID,
                "turn": ["id": "closing", "status": "completed", "items": [["type": "agentMessage", "text": "Finished safely"]]]])
            c.parkSettledTerminals()
            XCTAssertEqual(stopped, [lead.id]); XCTAssertTrue(c.state.sessions[2].archived)
            XCTAssertEqual(c.state.sessions[2].latestOutput, "Finished safely")
            if !background {
                try c.setGoalStatus(parent.id, status: "done")
                XCTAssertThrowsError(try c.setGoalStatus(goal.id, status: "active"))
                try c.setGoalStatus(parent.id, status: "active")
                XCTAssertFalse(c.state.sessions[1].archived)
                XCTAssertTrue(c.state.sessions[2].archived)
                try c.setGoalStatus(goal.id, status: "active")
                XCTAssertEqual(c.goalOwner(c.state.goals![1])?.id, lead.id)
            }
        }
    }

    func testPendingWorkAndExternalTerminalsDelayParking() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root)
        c.state = workspace()
        let lead = c.state.sessions[1], id = lead.id
        c.inFlight.insert(id)
        try c.setGoalStatus(c.state.goals![0].id, status: "done")
        XCTAssertFalse(c.state.sessions[1].archived)
        c.inFlight.remove(id); c.executingTools[id] = 1
        c.parkSettledTerminals(); XCTAssertFalse(c.state.sessions[1].archived)
        c.executingTools[id] = nil
        c.claudeToolTasks.insert("codex:\(lead.threadID):call")
        c.parkSettledTerminals(); XCTAssertFalse(c.state.sessions[1].archived)
        c.claudeToolTasks.removeAll()
        c.attention = [Attention(id: "q", wireID: "q", method: "item/commandExecution/requestApproval", params: [:], sessionID: id, generation: 0)]
        c.parkSettledTerminals(); XCTAssertFalse(c.state.sessions[1].archived)
        c.attention = []; c.claudeBackgroundTasks[id] = ["build"]
        c.parkSettledTerminals(); XCTAssertFalse(c.state.sessions[1].archived)
        c.claudeBackgroundTasks[id] = nil
        let marker = root.appendingPathComponent("terminal-\(id).pid")
        try String(ProcessInfo.processInfo.processIdentifier).write(to: marker, atomically: true, encoding: .utf8)
        c.parkSettledTerminals(); XCTAssertFalse(c.state.sessions[1].archived)
        try FileManager.default.removeItem(at: marker)
        c.parkSettledTerminals(); XCTAssertTrue(c.state.sessions[1].archived)
    }

    func testLaunchArchives470LeadsInOneSaveAndRecoversDeferredCleanup() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var state = workspace(done: 470, open: 44)
        for i in 1...470 {
            state.sessions[i].activity = i.isMultiple(of: 2) ? "Unknown" : "Idle"
            state.sessions[i].goalArchiveRevision = 0
        }
        state.sessions[1].modelChoice = ModelChoice(provider: .claude, model: "m", effort: "low")
        state.sessions[1].hibernatedAt = Date()
        state.goals![470].status = "snoozed"
        let parent = state.goals![0], child = state.goals![471]
        state.goals![471].parentGoalID = parent.id
        var busy = state.sessions[2]; busy.id = "busy"; busy.activeTurn = "turn"; busy.activity = "Running"
        var attached = state.sessions[3]; attached.id = "attached"; attached.terminalPID = 123
        var history = state.sessions[4]; history.id = "history"; history.retiredAt = Date()
        state.sessions += [busy, attached, history]
        try Store(url: database).save(state)
        func saves() throws -> String? {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            defer { sqlite3_close(db) }
            return try StoreRows.text(db, "SELECT value FROM meta WHERE key='saves'")
        }
        XCTAssertEqual(try saves(), "1")
        do {
            let c = try Coordinator(directory: root)
            XCTAssertEqual(c.state.sessions.filter(\.archived).count, 471)
            XCTAssertEqual(c.pendingTerminalParking, [busy.id, attached.id])
            XCTAssertEqual(try saves(), "2")
            let saved = try Store.readOnlySnapshot(database)
            XCTAssertTrue(saved.sessions[1...470].allSatisfy { $0.archived && $0.goalArchiveRevision == nil && $0.hibernatedAt == nil })
            XCTAssertFalse(saved.sessions[0].archived); XCTAssertFalse(saved.sessions[471].archived)
            XCTAssertTrue(saved.sessions[472].archived)
            XCTAssertTrue(saved.sessions[473...].allSatisfy { !$0.archived })
            XCTAssertEqual(saved.sessions[471].activity, "Idle")
        }
        let again = try Coordinator(directory: root)
        XCTAssertEqual(try saves(), "2")
        XCTAssertEqual(again.pendingTerminalParking, [busy.id, attached.id])
        again.state.sessions[515].activeTurn = nil; again.state.sessions[515].activity = "Idle"
        again.parkSettledTerminals()
        XCTAssertTrue(again.view.session(busy.id)!.archived)
        XCTAssertFalse(again.view.session(attached.id)!.archived)
        try again.setGoalStatus(parent.id, status: "active")
        XCTAssertEqual(again.goalOwner(child)?.threadID, state.sessions[472].threadID)
    }

    func testReopenAfterRestartResumesUnknownCodexLeadBeforeReview() async throws {
        let state = workspace(done: 1, open: 0)
        let lead = state.sessions[1], goal = state.goals![0]
        try Store(url: database).save(state)
        let log = root.appendingPathComponent("requests")
        let peer = try WebSocketFixture(threadLifecycle: true, methodLog: log)
        let c = try Coordinator(directory: root)
        defer { c.client.disconnect(); withExtendedLifetime(peer) {}; try? FileManager.default.removeItem(at: root) }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        c.deferredThreads.insert(lead.id)
        XCTAssertEqual(c.view.session(lead.id)?.activity, "Unknown")
        try c.setGoalStatus(goal.id, status: "active")
        await c.goalWorkTasks[goal.id]?.value
        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        let resume = try XCTUnwrap(calls.firstIndex(of: "thread/resume thread-0"))
        XCTAssertLessThan(resume, try XCTUnwrap(calls.firstIndex(of: "turn/start thread-0")))
        XCTAssertEqual(c.goalOwner(goal)?.id, lead.id)
        XCTAssertTrue(c.view.session(lead.id)!.readOnly)
    }

    func testReopenKeepsTheSameConversationAndPermissionsAcrossProviders() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for provider in AgentProvider.allCases {
            let directory = root.appendingPathComponent(provider.rawValue)
            var state = workspace(done: 1, open: 0)
            state.sessions[1].activity = "Unknown"
            state.sessions[1].modelChoice = ModelChoice(provider: provider, model: "m", effort: "low")
            if provider == .claude { state.sessions[1].claudePermissionMode = ClaudePermissionMode(threadID: "thread-0", mode: "plan") }
            let lead = state.sessions[1], goal = state.goals![0]
            try Store(url: directory.appendingPathComponent("ymux.sqlite")).save(state)
            let c = try Coordinator(directory: directory)
            XCTAssertTrue(c.state.sessions[1].archived)
            try c.setGoalStatus(goal.id, status: "active")
            let restored = try XCTUnwrap(c.goalOwner(goal))
            XCTAssertEqual(restored.id, lead.id); XCTAssertFalse(restored.archived)
            XCTAssertEqual(restored.threadID, lead.threadID); XCTAssertEqual(restored.latestOutput, lead.latestOutput)
            XCTAssertEqual(restored.modelChoice, lead.modelChoice); XCTAssertTrue(restored.readOnly)
            XCTAssertEqual(restored.claudePermissionMode, lead.claudePermissionMode)
            XCTAssertEqual(restored.revision, lead.revision + 1)
        }
    }
}
