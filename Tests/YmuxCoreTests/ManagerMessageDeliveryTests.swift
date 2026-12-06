import XCTest
@testable import YmuxCore

/// #110: a manager's message to its own report must reach it even if the worker
/// never chooses to read its inbox.
final class ManagerMessageDeliveryTests: XCTestCase {
    @MainActor private func fixture(goal hasGoal: Bool = true) throws -> (Coordinator, URL, Session, Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-message-test-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Owner", workspace: dir.path, manager: true); manager.threadID = "manager"
        var worker = Session(projectID: "meta", title: "Worker", workspace: dir.path); worker.threadID = "worker"; worker.parentID = manager.id
        let goal = Goal(managerID: manager.id, title: "Ship")
        if hasGoal { worker.goalID = goal.id; c.state.goals = [goal] }
        c.state.sessions = [manager, worker]
        return (c, dir, manager, worker)
    }
    @MainActor private func connect(_ c: Coordinator, _ peer: WebSocketFixture) async throws {
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
    }

    @MainActor func testIdleWorkerStartsTurnWithMessageAndKeepsItUntilAcknowledged() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await connect(c, peer)
        let result = try await c.deliverMessage(from: m.id, to: w.id, text: "Stop the migration; use the new schema")
        XCTAssertEqual(result["status"] as? String, "started_turn")
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start"])
        XCTAssertTrue(c.state.sessions[1].intent.contains("Stop the migration; use the new schema"))
        XCTAssertTrue(c.state.sessions[1].intent.contains(string(result["message_id"])), "The pushed text names the inbox ID to acknowledge")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "delivered")
        try c.acknowledgeInbox(w.id, ids: [string(result["message_id"])])
        XCTAssertEqual(c.pendingUpdateCount, 0)
    }

    @MainActor func testRunningWorkerIsSteeredAndALostSteerStaysUnread() async throws {
        for lost in [false, true] {
            let (c, dir, m, w) = try fixture()
            defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
            let peer = try WebSocketFixture(dropSteers: lost); defer { withExtendedLifetime(peer) {} }
            try await connect(c, peer)
            c.state.sessions[1].activeTurn = "busy-turn"; c.state.sessions[1].activity = "Running"
            let result = try await c.deliverMessage(from: m.id, to: w.id, text: "Priority changed")
            XCTAssertEqual(result["status"] as? String, lost ? "delivery_unknown" : "steered")
            XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/steer"])
            // A lost one counts as not delivered: it goes again with the next delivery (#406).
            XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, lost ? "pending" : "delivered")
            let restored = try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite"))
            XCTAssertEqual(restored.supervisorUpdates?.first?.delivery, lost ? "pending" : "delivered")
        }
    }

    @MainActor func testQueueOptOutPeersAndUpwardMessagesNeverStartOrSteer() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await connect(c, peer)
        var other = Session(projectID: "meta", title: "Peer", workspace: dir.path); other.threadID = "peer"; other.parentID = m.id
        c.state.sessions.append(other)
        let upward = try await c.deliverMessage(from: w.id, to: m.id, text: "Question")
        let sideways = try await c.deliverMessage(from: w.id, to: other.id, text: "Peer note")
        XCTAssertEqual([upward, sideways].map { $0["status"] as? String }, ["queued", "queued"])
        do { _ = try await c.deliverMessage(from: w.id, to: other.id, text: "Now", delivery: "now"); XCTFail("Only a manager can push") } catch {}
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.delivery == "pending" })
    }

    /// #244, #245: a message to a running Claude worker doesn't stop its step: it goes
    /// out with the next tool result, once, and only a manager's directs the work.
    @MainActor func testRunningClaudeWorkerGetsTheMessageAtItsNextStep() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let index = c.state.sessions.firstIndex { $0.id == w.id }!
        c.state.sessions[index].modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low")
        c.state.sessions[index].activeTurn = "turn"; c.state.sessions[index].activity = "Running"
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.claudePlugins[w.id] = dir.appendingPathComponent("binding")
        c.claudeReady.insert(w.id); c.claudeHeartbeats[w.id] = Date()
        var peer = Session(projectID: "meta", title: "Peer", workspace: dir.path); peer.threadID = "peer"
        c.state.sessions.append(peer)
        for delivery in ["auto", "queue"] {
            let sent = try await c.deliverMessage(from: m.id, to: w.id, text: "Open it as a draft, " + delivery, delivery: delivery)
            XCTAssertEqual(sent["status"] as? String, "next_step")
            XCTAssertFalse(string(sent["note"]).isEmpty, "The sender is told what will happen")
        }
        let sideways = try await c.deliverMessage(from: peer.id, to: w.id, text: "Peer note")
        XCTAssertEqual(sideways["status"] as? String, "next_step")
        XCTAssertTrue(c.claudeCommands[w.id]?.isEmpty ?? true, "Nothing stops the step in progress")
        XCTAssertTrue(c.state.receipts.isEmpty)

        func nextStep(thread: String = "worker") async throws -> Object {
            try await c.claudeRequest(w.id, operation: "next-step-mail", body: ["binding": "binding", "threadId": thread])
        }
        let other = try await nextStep(thread: "another-conversation")
        XCTAssertNil(other["text"], "Only the worker's own conversation collects it")
        let mail = string(try await nextStep()["text"])
        let messages = c.state.supervisorUpdates!.filter { $0.sourceID == m.id }
        XCTAssertEqual(messages.count, 2)
        for message in messages {
            XCTAssertTrue(mail.contains(message.detail) && mail.contains(message.id), mail)
            XCTAssertEqual(message.delivery, "delivered")
        }
        XCTAssertTrue(mail.contains("your manager") && mail.contains("Apply it to your current work now"), mail)
        let fromPeer = try XCTUnwrap(mail.range(of: "Message from Peer"), mail)
        XCTAssertTrue(mail[fromPeer.lowerBound...].contains("Peer note") && mail[fromPeer.lowerBound...].contains("agent evidence"), mail)
        XCTAssertFalse(mail[fromPeer.lowerBound...].contains("your manager"), "A peer's message doesn't speak as a manager")
        XCTAssertEqual(c.state.supervisorUpdates?.first { $0.sourceID == peer.id }?.delivery, "delivered")
        let again = try await nextStep()
        XCTAssertNil(again["text"], "Each message goes once")
        XCTAssertEqual(try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite")).supervisorUpdates?.filter { $0.delivery == "delivered" }.count, 3, "It survives a restart as delivered")

        // Only an explicit now stops the step.
        let urgent = Task { try await c.deliverMessage(from: m.id, to: w.id, text: "Stop", delivery: "now") }
        defer { urgent.cancel() }
        for _ in 0..<100 where c.claudeCommands[w.id]?.isEmpty ?? true { c.claudeHeartbeats[w.id] = Date(); try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(string(c.claudeCommands[w.id]?.first?["operation"]), "interrupt")
    }

    /// #244: if the worker's turn ends before a next step, it still gets the message,
    /// in a new turn, and it says who sent it.
    @MainActor func testAManagersMessageIsDeliveredWhenTheTurnEndsFirst() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await connect(c, peer)
        _ = try c.sendMessage(from: m.id, to: w.id, text: "Open it as a draft PR")
        await c.deliverIdleMail(now: Date().addingTimeInterval(Coordinator.idleMailGrace + 1))
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start"])
        let intent = c.state.sessions.first { $0.id == w.id }!.intent
        XCTAssertTrue(intent.contains("Open it as a draft PR") && intent.contains("from your manager, Owner"), intent)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "delivered")
    }

    /// #245: peer and upward messages reach a running Codex agent at once, without any
    /// authority, and only the sender's own manager can interrupt.
    @MainActor func testPeerAndUpwardMessagesReachARunningCodexAgent() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await connect(c, server)
        // A lead under the front conversation, which keeps its own mail.
        var front = Session(projectID: "meta", title: "Front", workspace: dir.path, manager: true); front.threadID = "front"
        var other = Session(projectID: "meta", title: "Peer", workspace: dir.path); other.threadID = "peer"; other.parentID = m.id
        c.state.sessions.insert(front, at: 0); c.state.sessions.append(other)
        c.state.sessions[c.state.sessions.firstIndex { $0.id == m.id }!].parentID = front.id
        XCTAssertEqual(c.topManager?.id, front.id)
        for id in [m.id, other.id] {
            let i = c.state.sessions.firstIndex { $0.id == id }!
            c.state.sessions[i].activeTurn = "turn"; c.state.sessions[i].activity = "Running"
        }
        let upward = try await c.deliverMessage(from: w.id, to: m.id, text: "Blocked on credentials")
        let sideways = try await c.deliverMessage(from: w.id, to: other.id, text: "Schema moved to v2")
        XCTAssertEqual([upward, sideways].map { $0["status"] as? String }, ["steered", "steered"])
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/steer", "turn/steer"])
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.delivery == "delivered" })
        let up = c.state.sessions.first { $0.id == m.id }!.intent, side = c.state.sessions.first { $0.id == other.id }!.intent
        XCTAssertTrue(up.contains("your report, Worker") && up.contains("agent evidence"), up)
        XCTAssertTrue(side.contains("Message from Worker") && side.contains("agent evidence") && !side.contains("your manager"), side)
    }

    /// #245: the user's front conversation doesn't take other sessions' messages mid-turn.
    @MainActor func testFrontConversationKeepsItsMail() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        c.state.settings.claudeExecutable = "/usr/bin/true"
        let i = c.state.sessions.firstIndex { $0.id == m.id }!
        c.state.sessions[i].modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low")
        c.state.sessions[i].activeTurn = "turn"; c.state.sessions[i].activity = "Running"
        c.claudePlugins[m.id] = dir.appendingPathComponent("binding")
        XCTAssertEqual(c.topManager?.id, m.id)
        let sent = try await c.deliverMessage(from: w.id, to: m.id, text: "Report for the front conversation")
        XCTAssertEqual(sent["status"] as? String, "queued"); XCTAssertTrue(string(sent["note"]).contains("goal manager"))
        let mail = try await c.claudeRequest(m.id, operation: "next-step-mail", body: ["binding": "binding", "threadId": "manager"])
        XCTAssertNil(mail["text"]); XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending")
    }

    /// A wait result goes into the agent's context each time it's woken, so what it
    /// repeats around the messages has to stay small.
    @MainActor func testAnEmptyInboxResultStaysSmall() throws {
        let (c, dir, _, w) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertLessThan(jsonText(c.inboxResult(w.id)).count, 400)
    }

    /// A Claude agent's wait doesn't depend on Codex, which may not even be installed.
    /// Without this it returned at once, and the agent spent a model request per wait.
    @MainActor func testAClaudeAgentCanWaitWithoutCodex() async throws {
        let (c, dir, m, w) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(c.client.connected)
        let codex = await c.waitForInbox(w.id, timeout: 0.05)
        XCTAssertEqual(codex["reason"] as? String, "disconnected")
        let i = c.state.sessions.firstIndex { $0.id == w.id }!
        c.state.sessions[i].modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low")
        let timedOut = await c.waitForInbox(w.id, timeout: 0.05)
        XCTAssertEqual(timedOut["reason"] as? String, "timeout")
        async let woken = c.waitForInbox(w.id, timeout: 5)
        try await Task.sleep(nanoseconds: 100_000_000)
        let sent = try await c.deliverMessage(from: m.id, to: w.id, text: "Next")
        XCTAssertEqual(sent["status"] as? String, "resumed_wait")
        let result = await woken
        XCTAssertEqual(result["reason"] as? String, "updates")
    }

    @MainActor func testIdleWorkerWithoutGoalStaysQueued() async throws {
        let (c, dir, m, w) = try fixture(goal: false)
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await connect(c, peer)
        let result = try await c.deliverMessage(from: m.id, to: w.id, text: "Later")
        XCTAssertEqual(result["status"] as? String, "queued")
        XCTAssertTrue(string(result["note"]).contains("ymux_send_instruction"))
        XCTAssertTrue(c.state.receipts.isEmpty); XCTAssertTrue(c.state.goals?.isEmpty ?? true, "Delivery must not create a goal")
    }
}
