import XCTest
@testable import YmuxCore

final class InboxTests: XCTestCase {
    @MainActor func fixture() throws -> (Coordinator, URL, Session, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try Coordinator(directory: root)
        var manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true); manager.threadID = "manager"
        var worker = Session(projectID: "other", title: "Worker", workspace: root.path); worker.threadID = "worker"; worker.parentID = manager.id
        c.state.sessions = [manager, worker]
        return (c, root, manager, worker)
    }
    @MainActor func testReadRequiresExplicitRecipientScopedAckAndKeepsNewMessages() throws {
        let (c, root, m, w) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(Set(c.inboxResult(m.id).keys), ["messages", "has_more"])
        let first = try c.sendMessage(from: w.id, to: m.id, text: "one")
        XCTAssertTrue(string(c.inboxResult(m.id)["note"]).contains("execution permission"), "Unrefreshed Codex policy")
        c.notePolicy(m, threadID: m.threadID)
        let inbox = c.inboxResult(m.id)
        XCTAssertEqual(Set(inbox.keys), ["messages", "has_more"])
        let messages = try XCTUnwrap(inbox["messages"] as? [Object])
        XCTAssertEqual(messages.count, 1)
        let row = try XCTUnwrap(messages.first)
        XCTAssertEqual(row["origin"] as? String, "agent")
        XCTAssertEqual(row["id"] as? String, first["message_id"] as? String)
        XCTAssertEqual(row["sender_id"] as? String, w.id)
        XCTAssertEqual(row["text"] as? String, "one")
        XCTAssertNotNil(row["previous_delivery"])
        _ = try c.sendMessage(from: w.id, to: m.id, text: "two")
        try c.acknowledgeInbox(w.id, ids: [string(first["message_id"])])
        XCTAssertEqual(c.pendingUpdateCount, 2)
        try c.acknowledgeInbox(m.id, ids: [string(first["message_id"])])
        XCTAssertEqual(c.pendingUpdateCount, 1)
        let reloaded = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertEqual(reloaded.supervisorUpdates?.first?.detail, "two")
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testLifecycleCoalescingNeverDeletesPeerMessages() throws {
        let (c, root, m, w) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try c.sendMessage(from: w.id, to: m.id, text: "question")
        c.enqueueUpdate(from: w.id, kind: "Turn completed", detail: "first result")
        c.enqueueUpdate(from: w.id, kind: "Turn completed", detail: "latest result")
        XCTAssertEqual(c.pendingUpdateCount, 2)
        XCTAssertTrue(jsonText(c.inboxResult(m.id)).contains("question"))
        XCTAssertTrue(jsonText(c.inboxResult(m.id)).contains("latest result"))
    }
    @MainActor func testWaitResumesOnlyForSelectedSourceWithoutStartingTurn() async throws {
        let (c, root, m, w) = try fixture()
        defer { c.cancelInboxWaits(reason: "test done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let waiting = Task { await c.waitForInbox(m.id, sources: [w.id], timeout: 5) }
        await Task.yield(); XCTAssertTrue(c.waitingSessionIDs.contains(m.id))
        var other = Session(projectID: "third", title: "Other", workspace: root.path); other.parentID = m.id; c.state.sessions.append(other)
        _ = try c.sendMessage(from: other.id, to: m.id, text: "unrelated")
        XCTAssertTrue(c.waitingSessionIDs.contains(m.id))
        c.recordCompletion(sessionID: w.id, turn: ["id": "one", "status": "completed", "items": [["type": "agentMessage", "text": "result"]]])
        let result = await waiting.value
        XCTAssertEqual(result["reason"] as? String, "updates")
        XCTAssertEqual((result["messages"] as? [Object])?.count, 1)
        XCTAssertFalse(c.waitingSessionIDs.contains(m.id)); XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertEqual(c.pendingUpdateCount, 2)
    }
    @MainActor func testHumanInputTimeoutAndCancellationReleaseWait() async throws {
        let (c, root, m, _) = try fixture()
        defer { c.cancelInboxWaits(reason: "test done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let waiting = Task { await c.waitForInbox(m.id, timeout: 5) }; await Task.yield()
        c.client.onNotification?("item/started", ["threadId": "manager", "item": ["type": "userMessage", "content": [["type": "text", "text": "new human direction"]]]])
        let human = await waiting.value
        XCTAssertTrue(string(human["reason"]).contains("Human input")); XCTAssertFalse(c.waitingSessionIDs.contains(m.id))
        let timeout = await c.waitForInbox(m.id, timeout: 0.02)
        XCTAssertEqual(timeout["reason"] as? String, "timeout")
        let cancelled = Task { await c.waitForInbox(m.id, timeout: 5) }; await Task.yield(); cancelled.cancel()
        let result = await cancelled.value
        XCTAssertEqual(result["reason"] as? String, "cancelled"); XCTAssertTrue(c.waitingSessionIDs.isEmpty)
    }
    /// Claude Code holds a finished background command's notification until the
    /// pending tool call returns, so queuing it ends the wait (#177).
    @MainActor func testClaudeQueuedNotificationReleasesWait() async throws {
        let (c, root, m, _) = try fixture()
        defer { c.cancelInboxWaits(reason: "test done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        c.state.sessions[0].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        c.claudePlugins[m.id] = root.appendingPathComponent("binding")
        let waiting = Task { await c.waitForInbox(m.id, timeout: 5) }; await Task.yield()
        // A record from a conversation the session no longer follows is ignored.
        _ = try await c.claudeRequest(m.id, operation: "queued", body: ["binding": "binding", "threadId": "old", "kind": "task-notification"])
        XCTAssertTrue(c.waitingSessionIDs.contains(m.id))
        _ = try await c.claudeRequest(m.id, operation: "queued", body: ["binding": "binding", "threadId": "manager", "kind": "task-notification"])
        let result = await waiting.value
        XCTAssertTrue(string(result["reason"]).contains("background task finished"))
        XCTAssertFalse(c.waitingSessionIDs.contains(m.id))
        // The notification is Claude's own work, not new direction: the intent stays.
        XCTAssertEqual(c.state.sessions[0].revision, m.revision)
        // Nothing to release when no wait is pending, and a plugin that does
        // not report `pending` also reports removals, so its record is not kept.
        _ = try await c.claudeRequest(m.id, operation: "queued", body: ["binding": "binding", "threadId": "manager", "kind": "message"])
        XCTAssertTrue(c.waitingSessionIDs.isEmpty)
        let unaffected = await c.waitForInbox(m.id, timeout: 0.05)
        XCTAssertEqual(string(unaffected["reason"]), "timeout")
    }
    /// A notification queued between tool calls, before the wait starts, is
    /// still undelivered then, so the wait returns at once (#184).
    @MainActor func testClaudeNotificationQueuedBeforeWaitReturnsAtOnce() async throws {
        let (c, root, m, _) = try fixture()
        defer { c.cancelInboxWaits(reason: "test done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        c.state.sessions[0].modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        c.claudePlugins[m.id] = root.appendingPathComponent("binding")
        func queued(removed: Bool, pending: Int) async throws {
            _ = try await c.claudeRequest(m.id, operation: "queued", body: ["binding": "binding", "threadId": "manager", "kind": "task-notification", "removed": removed, "pending": pending])
        }
        try await queued(removed: false, pending: 1)
        let first = await c.waitForInbox(m.id, timeout: 5)
        XCTAssertTrue(string(first["reason"]).contains("background task finished"))
        XCTAssertFalse(c.waitingSessionIDs.contains(m.id))
        // That return delivers the notification; the next wait does not repeat it.
        let second = await c.waitForInbox(m.id, timeout: 0.05)
        XCTAssertEqual(string(second["reason"]), "timeout")
        // A message delivered without a wait in between leaves nothing behind.
        try await queued(removed: false, pending: 1)
        try await queued(removed: true, pending: 0)
        let third = await c.waitForInbox(m.id, timeout: 0.05)
        XCTAssertEqual(string(third["reason"]), "timeout")
    }
    @MainActor func testResolvedRequestAndReconnectCancelWithoutConsumingInbox() async throws {
        let (c, root, m, w) = try fixture()
        defer { c.cancelInboxWaits(reason: "test done"); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        let waiting = Task { await c.waitForInbox(m.id, timeout: 5, requestKey: "42") }; await Task.yield()
        c.client.onNotification?("serverRequest/resolved", ["requestId": 42])
        let result = await waiting.value; XCTAssertEqual(result["reason"] as? String, "Tool request resolved")
        _ = try c.sendMessage(from: w.id, to: m.id, text: "retained")
        c.cancelInboxWaits(reason: "disconnected")
        XCTAssertEqual(c.pendingUpdateCount, 1)
    }
    @MainActor func testLegacyAutomaticFlagCannotStartReviewAndWorkersCannotManage() async throws {
        let (c, root, m, w) = try fixture()
        defer { c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        c.enqueueUpdate(from: w.id, kind: "Turn completed", detail: "done")
        c.maintenanceEnabled = true; c.lastReconciliation = Date()
        await c.maintenanceTick()
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertEqual(c.pendingUpdateCount, 1)
        await c.client.onRequest?(99, "item/tool/call", ["threadId": "worker", "callId": "worker-management", "tool": "ymux_archive_worker", "arguments": ["session_id": m.id, "expected_revision": 0]])
        XCTAssertEqual(c.state.sessions.count, 2); XCTAssertFalse(c.state.sessions[0].archived)
        XCTAssertTrue(c.state.toolResults["worker-management"]?.contains("Management operations require a manager") == true)
    }

    /// The front conversation has no standing wait, so automatic leads' reports
    /// piled up in its inbox, and nothing removed mail to archived sessions (#153).
    @MainActor func testAutomaticLeadsDontReportToTheFrontManagerAndUnreadableMailIsPruned() throws {
        let (c, root, front, worker) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var goal = Goal(managerID: "", title: "Led"); goal.automaticOwner = true
        var lead = Session(projectID: "other", title: "Goal · Led", workspace: root.path, manager: true)
        lead.threadID = "lead"; lead.parentID = front.id; lead.coordinatorGoalID = goal.id
        goal.managerID = lead.id; c.state.goals = [goal]
        var leadWorker = Session(projectID: "other", title: "Lead worker", workspace: root.path); leadWorker.threadID = "lead-worker"; leadWorker.parentID = lead.id
        c.state.sessions += [lead, leadWorker]
        c.recordCompletion(sessionID: lead.id, turn: ["id": "lead-1", "status": "completed", "items": [["type": "agentMessage", "text": "lead result"]]])
        c.recordCompletion(sessionID: leadWorker.id, turn: ["id": "worker-1", "status": "completed", "items": [["type": "agentMessage", "text": "worker result"]]])
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.managerID), [lead.id], "only the lead hears from its worker")
        XCTAssertEqual(c.state.sessions.first { $0.id == lead.id }?.latestOutput, "lead result")

        // Records saved before this change, and mail left behind by archiving.
        var archivedLead = Session(projectID: "other", title: "Goal · Old", workspace: root.path, manager: true); archivedLead.archived = true
        var archivedWorker = Session(projectID: "other", title: "Old worker", workspace: root.path); archivedWorker.archived = true
        c.state.sessions += [archivedLead, archivedWorker]
        var feedback = SupervisorUpdate(sourceID: "human", managerID: archivedLead.id, kind: "Goal message", detail: "kept"); feedback.goalID = goal.id
        c.state.supervisorUpdates? += [
            SupervisorUpdate(sourceID: lead.id, managerID: front.id, kind: "Turn completed", detail: "lead report"),
            SupervisorUpdate(sourceID: archivedLead.id, managerID: front.id, kind: "Turn completed", detail: "archived report"),
            SupervisorUpdate(sourceID: front.id, managerID: archivedWorker.id, kind: "Message", detail: "to archived"),
            SupervisorUpdate(sourceID: archivedWorker.id, managerID: front.id, kind: "Message", detail: "from archived"),
            SupervisorUpdate(sourceID: worker.id, managerID: front.id, kind: "Turn completed", detail: "live report"),
            feedback,
        ]
        XCTAssertTrue(c.pruneUnreadableInbox())
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.detail), ["worker result", "from archived", "live report", "kept"])
        XCTAssertFalse(c.pruneUnreadableInbox())
    }
}
