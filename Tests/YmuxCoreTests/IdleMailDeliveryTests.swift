import XCTest
@testable import YmuxCore

/// #111: peer and upward messages must not sit unread once their recipient is idle.
final class IdleMailDeliveryTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, top: Session, lead: Session, worker: Session, peer: Session) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-idle-mail-test-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var top = Session(projectID: "meta", title: "Top", workspace: dir.path, manager: true); top.threadID = "top"
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true); lead.threadID = "lead"; lead.parentID = top.id
        var worker = Session(projectID: "meta", title: "Worker", workspace: dir.path); worker.threadID = "worker"; worker.parentID = lead.id
        var peer = Session(projectID: "meta", title: "Peer", workspace: dir.path); peer.threadID = "peer"; peer.parentID = lead.id
        let goal = Goal(managerID: lead.id, title: "Ship")
        worker.goalID = goal.id; peer.goalID = goal.id
        c.state.goals = [goal]; c.state.sessions = [top, lead, worker, peer]
        return (c, dir, top, lead, worker, peer)
    }
    private var later: Date { Date().addingTimeInterval(Coordinator.idleMailGrace + 1) }

    @MainActor func testIdlePeerAndOwnerReceiveUnreadMailOnceAfterGrace() async throws {
        let (c, dir, _, lead, worker, peer) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        let sideways = try await c.deliverMessage(from: worker.id, to: peer.id, text: "Schema moved to v2")
        let upward = try await c.deliverMessage(from: worker.id, to: lead.id, text: "Blocked on credentials")
        await c.deliverIdleMail()
        XCTAssertTrue(c.state.receipts.isEmpty, "The grace period lets a sender dispatch first")

        await c.deliverIdleMail(now: later)
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start", "turn/start"])
        let leadIntent = c.state.sessions.first { $0.id == lead.id }!.intent
        let peerIntent = c.state.sessions.first { $0.id == peer.id }!.intent
        XCTAssertTrue(leadIntent.contains("Blocked on credentials") && leadIntent.contains(string(upward["message_id"])))
        XCTAssertTrue(peerIntent.contains("Schema moved to v2") && peerIntent.contains(string(sideways["message_id"])))
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.delivery == "delivered" })
        XCTAssertNil(c.state.goals?.first?.coordinatorGeneration, "Delivery does not reassign goals")

        // Unacknowledged mail stays readable but is not pushed again.
        for i in c.state.sessions.indices { c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle" }
        await c.deliverIdleMail(now: later.addingTimeInterval(60))
        XCTAssertEqual(c.state.receipts.count, 2)
        XCTAssertEqual(c.state.supervisorUpdates?.count, 2)
    }

    @MainActor func testBusyWaitingQueuedFrontAndSnoozedRecipientsKeepTheirMail() async throws {
        let (c, dir, top, lead, worker, peer) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        // The user's front conversation keeps its mail while the user is writing to it (#393).
        c.managerComposerHasDraft = { _ in true }
        _ = try await c.deliverMessage(from: lead.id, to: top.id, text: "For the user's front conversation")
        // Mail left while a recipient runs isn't for a turn it hasn't ended.
        c.state.sessions[3].activeTurn = "busy"; c.state.sessions[3].activity = "Running"
        _ = try c.sendMessage(from: worker.id, to: peer.id, text: "Busy peer")
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty)

        // A snoozed goal pauses automation for its workers.
        c.state.sessions[3].activeTurn = nil; c.state.sessions[3].activity = "Idle"
        c.state.goals?[0].status = "snoozed"; c.state.goals?[0].snoozedUntil = Date().addingTimeInterval(3600)
        await c.deliverIdleMail(now: later)
        XCTAssertTrue(c.state.receipts.isEmpty)
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.delivery == "pending" })
    }

    /// #406: a lost start counts as not delivered; the mail goes again a minute later, saying it may repeat.
    @MainActor func testALostStartGoesAgain() async throws {
        let (c, dir, _, lead, worker, _) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let server = try WebSocketFixture(dropTurns: true); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        _ = try await c.deliverMessage(from: worker.id, to: lead.id, text: "Result ready")
        await c.deliverIdleMail(now: later)
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start"])
        XCTAssertEqual(c.state.supervisorUpdates?.first?.delivery, "pending")
        let second = try WebSocketFixture(); defer { withExtendedLifetime(second) {} }
        try await c.client.connect(endpoint: second.endpoint, token: "test")
        c.state.sessions[1].activity = "Idle"
        await c.deliverIdleMail(now: later.addingTimeInterval(30))
        XCTAssertEqual(c.state.receipts.count, 1, "a minute later")
        await c.deliverIdleMail(now: later.addingTimeInterval(120))
        XCTAssertEqual(c.state.receipts.map(\.state), ["Outcome unknown", "Accepted"])
        XCTAssertTrue(c.state.receipts[1].detail.hasPrefix(Coordinator.resendNote))
    }

    /// #172: a lead with several workers got at most six delivery turns an hour,
    /// so later reports sat unread while the workers waited on it.
    @MainActor func testEveryReportReachesAnIdleLeadWithoutAnHourlyLimit() async throws {
        let (c, dir, _, lead, worker, peer) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        for n in 1...8 {
            _ = try await c.deliverMessage(from: n.isMultiple(of: 2) ? worker.id : peer.id, to: lead.id, text: "Report \(n)")
            await c.deliverIdleMail(to: lead.id, now: later.addingTimeInterval(Double(n) * 60))
            XCTAssertEqual(c.state.receipts.count, n, "Report \(n) starts a turn")
            XCTAssertTrue(c.state.sessions.first { $0.id == lead.id }!.intent.contains("Report \(n)"))
            let i = c.state.sessions.firstIndex { $0.id == lead.id }!
            c.state.sessions[i].activeTurn = nil; c.state.sessions[i].activity = "Idle"
        }
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.delivery == "delivered" })
    }

    /// #172: the inbox says why unread mail isn't being delivered.
    @MainActor func testHeldMailSaysWhy() async throws {
        let (c, dir, top, lead, _, _) = try fixture()
        defer { c.client.disconnect(); try? FileManager.default.removeItem(at: dir) }
        let server = try WebSocketFixture(); defer { withExtendedLifetime(server) {} }
        try await c.client.connect(endpoint: server.endpoint, token: "test")
        XCTAssertNil(c.idleMailHold(lead.id))
        // #393: an idle front conversation gets its mail too, unless the user is writing to it.
        XCTAssertNil(c.idleMailHold(top.id))
        c.managerComposerHasDraft = { _ in true }
        XCTAssertTrue(c.idleMailHold(top.id)?.contains("reply box") == true, "The front conversation keeps its mail while the user writes to it")
        let i = c.state.sessions.firstIndex { $0.id == lead.id }!
        c.state.sessions[i].activity = "Running"
        XCTAssertTrue(c.idleMailHold(lead.id)?.contains("running") == true)
        c.state.sessions[i].activity = "Idle"
        c.state.sessions[i].coordinatorGoalID = c.state.goals![0].id
        c.state.goals?[0].automaticOwner = true; c.state.goals?[0].workState = "human"
        XCTAssertFalse(c.idleMailHold(lead.id)?.contains("waiting for you") == true, "An owner waiting on the user still gets its mail")
    }
}
