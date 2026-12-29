import XCTest
@testable import YmuxCore
import YmuxProtocol

@MainActor final class ManagerInboxTests: XCTestCase {
    private func fixture() throws -> (Coordinator, URL, Session, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-manager-inbox-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: root.path, manager: true)
        manager.threadID = "manager"; manager.activity = "Idle"
        var lead = Session(projectID: "meta", title: "Lead", workspace: root.path, manager: true)
        lead.threadID = "lead"; lead.parentID = manager.id
        var goal = Goal(managerID: lead.id, title: "Build inbox signal")
        goal.automaticOwner = true; lead.coordinatorGoalID = goal.id
        c.state.sessions = [manager, lead]; c.state.goals = [goal]
        return (c, root, manager, lead)
    }
    private func requests(_ root: URL, _ method: String) throws -> [Object] {
        try String(contentsOf: root.appendingPathComponent("wire.jsonl"), encoding: .utf8).split(separator: "\n").map {
            object(try JSONSerialization.jsonObject(with: Data($0.utf8)))
        }.filter { string($0["method"]) == method }
    }
    private func reminder(_ c: Coordinator, _ manager: Session) -> String? {
        let params = c.turnParameters(["threadId": manager.threadID], session: manager)
        return object(object(params["additionalContext"])["ymux.manager-inbox.000"])["value"] as? String
    }

    func testUserTurnReminderAndSidebarCountRemainUntilExplicitAcknowledgement() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(payloadLog: root.appendingPathComponent("wire.jsonl")); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        XCTAssertNil(reminder(c, manager))
        let sent = try await c.deliverMessage(from: lead.id, to: manager.id, text: "Please ask the user to choose Tuesday")
        XCTAssertEqual(string(sent["status"]), "queued")
        let note = string(sent["note"])
        // #393: idle mail starts its turn after the grace period, as for other agents; sending doesn't.
        XCTAssertTrue(note.contains("starts a turn")); XCTAssertTrue(note.contains("nobody is typing"))
        XCTAssertTrue(note.contains("human action to your own goal"))
        XCTAssertTrue(c.state.receipts.isEmpty, "Sending a manager inbox message doesn't start a turn by itself")
        c.projection.applyIfStale()
        XCTAssertEqual(c.projection.managerInboxCount, 1)
        XCTAssertTrue(reminder(c, manager)?.contains("1 messages from other sessions") == true)
        XCTAssertTrue(reminder(c, manager)?.contains("Lead (goal: Build inbox signal)") == true)
        XCTAssertNil(c.managerInboxPrompt(lead))
        _ = try await c.messageGoalManager("Hello")
        let start = try XCTUnwrap(try requests(root, "turn/start").last)
        XCTAssertTrue(jsonText(start).contains("ymux.manager-inbox.000"))
        XCTAssertEqual(c.managerDiscussion.first?.body, "Hello", "Reminder isn't saved as the user's words")
        let messages = try XCTUnwrap(c.inboxResult(manager.id)["messages"] as? [Object])
        XCTAssertEqual(messages.count, 1)
        c.projection.applyIfStale(); XCTAssertEqual(c.projection.managerInboxCount, 1, "Reading isn't acknowledgement")
        try c.acknowledgeInbox(lead.id, ids: [string(sent["message_id"])])
        XCTAssertNotNil(reminder(c, manager), "Acknowledgement is recipient-scoped")
        try c.acknowledgeInbox(manager.id, ids: [string(sent["message_id"])])
        XCTAssertNil(reminder(c, manager))
        c.projection.applyIfStale(); XCTAssertEqual(c.projection.managerInboxCount, 0)
    }

    func testTerminalContextsAndSteeringIncludeReminderAndClearAfterAck() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(payloadLog: root.appendingPathComponent("wire.jsonl")); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let sent = try c.sendMessage(from: lead.id, to: manager.id, text: "Need a decision")
        c.state.sessions[0].activeTurn = "running"; c.state.sessions[0].activity = "Running"
        _ = try await c.messageGoalManager("One more thing")
        XCTAssertTrue(jsonText(try requests(root, "turn/steer").last ?? [:]).contains("ymux.manager-inbox.000"))
        // The same turn-parameter builder handles native Codex terminal start/steer.
        c.state.sessions[0].activeTurn = nil; c.state.sessions[0].activity = "Idle"
        c.state.sessions[0].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        c.claudePlugins[manager.id] = root.appendingPathComponent("binding")
        let result = try await c.terminalCLIRequest(manager.id, operation: "prompt", body: ["binding": "binding", "threadId": manager.threadID, "text": "Hello from terminal"])
        XCTAssertTrue(string(result["promptContext"]).contains("1 messages from other sessions"))
        XCTAssertNil(result["context"], "Claude receives stable instructions via system prompt, not per-turn prompt context")
        c.state.sessions[0].modelChoice = ModelChoice(provider: .pi, model: "test", effort: "low")
        XCTAssertTrue(string(c.terminalContextFields(c.state.sessions[0])["promptContext"]).contains("1 messages from other sessions"))
        XCTAssertFalse(string(c.terminalContextFields(c.state.sessions[0])["context"]).contains("messages from other sessions are waiting"), "inbox reminder goes with promptContext, not system prompt")
        try c.acknowledgeInbox(manager.id, ids: [string(sent["message_id"])])
        XCTAssertNil(c.terminalContextFields(c.state.sessions[0])["promptContext"])
    }

    func testClosedArchivedReplacedAndDeletedSendersRetireWithoutDeletingHistory() throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try c.sendMessage(from: lead.id, to: manager.id, text: "Legacy message")
        c.state.supervisorUpdates?[0].sourceGoalID = nil // old persisted messages had no provenance
        c.state.goals?[0].status = "done"
        XCTAssertEqual(c.view.managerInboxCount, 0); XCTAssertNil(reminder(c, manager))
        XCTAssertEqual((c.inboxResult(manager.id)["messages"] as? [Object])?.count, 0)
        XCTAssertEqual(c.pendingUpdateCount, 0)
        XCTAssertTrue(c.pruneUnreadableInbox()); XCTAssertFalse(c.pruneUnreadableInbox())
        XCTAssertEqual(c.state.supervisorUpdates?.count, 1)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.retirementReason, "Sender's goal is closed")
        let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertNotNil(saved.supervisorUpdates?.first?.retiredAt)
        XCTAssertEqual(saved.supervisorUpdates?.first?.detail, "Legacy message")
        c.state.goals?[0].status = "active"
        XCTAssertEqual(c.view.managerInboxCount, 0, "Reopening doesn't resurrect retired requests")
        for reason in ["Sender is archived", "Sender was replaced as goal lead", "Sender no longer exists"] {
            c.state.supervisorUpdates = []
            c.state.sessions = [manager, lead]; c.state.goals?[0].managerID = lead.id
            _ = try c.sendMessage(from: lead.id, to: manager.id, text: reason)
            if reason == "Sender is archived" { c.state.sessions[1].archived = true }
            else if reason == "Sender was replaced as goal lead" { c.state.goals?[0].managerID = "replacement" }
            else { c.state.sessions.removeLast() }
            XCTAssertEqual(c.view.managerInboxCount, 0)
            XCTAssertTrue(c.pruneUnreadableInbox())
            XCTAssertEqual(c.state.supervisorUpdates?.first?.retirementReason, reason)
        }
    }

    func testSnoozedGoalMailAndOtherRecipientsStayActionable() throws {
        let (c, root, manager, lead) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sent = try c.sendMessage(from: lead.id, to: manager.id, text: "Question while snoozed")
        c.state.goals?[0].status = "snoozed"
        XCTAssertFalse(c.pruneUnreadableInbox()); XCTAssertEqual(c.view.managerInboxCount, 1)
        XCTAssertEqual((c.inboxResult(manager.id)["messages"] as? [Object])?.count, 1)
        XCTAssertNotNil(c.state.supervisorUpdates?.first?.sourceGoalID)
        XCTAssertNil(c.state.supervisorUpdates?.first?.goalID, "Manager mail must not be readdressed on lead replacement")
        try c.acknowledgeInbox(manager.id, ids: [string(sent["message_id"])])
        _ = try c.sendMessage(from: lead.id, to: manager.id, text: "Already delivered, unacknowledged")
        c.state.supervisorUpdates?[0].delivery = "delivered"
        XCTAssertEqual(c.view.managerInboxCount, 1)
        _ = try c.sendMessage(from: manager.id, to: lead.id, text: "Other recipient")
        c.state.goals?[0].status = "done"
        XCTAssertTrue(c.pruneUnreadableInbox())
        XCTAssertEqual(c.state.supervisorUpdates?.last?.detail, "Other recipient")
        XCTAssertNil(c.state.supervisorUpdates?.last?.retiredAt)
    }

    func testRemoteHostManagerStateAndUserMessageShareTheReminder() async throws {
        let (c, root, manager, lead) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(payloadLog: root.appendingPathComponent("wire.jsonl")); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let service = HostService(model: c, hostName: "isolated", ymuxVersion: "test")
        XCTAssertEqual(service.managerState()?.inboxCount, 0)
        let sent = try c.sendMessage(from: lead.id, to: manager.id, text: "Remote decision")
        XCTAssertEqual(service.managerState()?.inboxCount, 1)
        _ = try await service.messageManager(HostAPI.ManagerMessage(text: "Hello from phone", requestID: UUID().uuidString))
        XCTAssertTrue(jsonText(try requests(root, "turn/start").last ?? [:]).contains("ymux.manager-inbox.000"))
        try c.acknowledgeInbox(manager.id, ids: [string(sent["message_id"])])
        XCTAssertEqual(service.managerState()?.inboxCount, 0)
        let old = HostAPI.ManagerState(sessionID: "old", title: "Old", provider: "codex", phase: "idle", phaseTitle: "Idle", running: false, clears: 0, total: 0)
        XCTAssertNil(try JSONDecoder().decode(HostAPI.ManagerState.self, from: JSONEncoder().encode(old)).inboxCount)
    }
}
