import XCTest
@testable import YmuxCore

final class SupervisionTests: XCTestCase {
    func testHierarchyRejectsSelfCyclesAndArchivedParentsAcrossProjects() throws {
        let root = Session(projectID: "meta", title: "Top", workspace: "/tmp", manager: true)
        var middle = Session(projectID: "other", title: "Middle", workspace: "/tmp", manager: true); middle.parentID = root.id
        var worker = Session(projectID: "third", title: "Worker", workspace: "/tmp"); worker.parentID = middle.id
        let sessions = [root, middle, worker]
        XCTAssertTrue(Hierarchy.isDescendant(worker.id, of: root.id, sessions: sessions))
        XCTAssertThrowsError(try Hierarchy.validateParent(childID: root.id, parentID: middle.id, sessions: sessions))
        XCTAssertThrowsError(try Hierarchy.validateParent(childID: middle.id, parentID: middle.id, sessions: sessions))
        XCTAssertThrowsError(try Hierarchy.validateParent(childID: middle.id, parentID: worker.id, sessions: sessions))
        XCTAssertNoThrow(try Hierarchy.validateParent(childID: worker.id, parentID: root.id, sessions: sessions))
        middle.archived = true
        XCTAssertThrowsError(try Hierarchy.validateParent(childID: worker.id, parentID: middle.id, sessions: [root, middle, worker]))
    }
    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var root = Session(projectID: "meta", title: "Top", workspace: dir.path, manager: true)
        root.threadID = "manager-thread"; root.updatedAt = .distantPast
        var worker = Session(projectID: "other", title: "Worker", workspace: dir.path)
        worker.parentID = root.id; worker.threadID = "worker-thread"
        c.state.sessions = [root, worker]
        return (c, dir, root.id, worker.id)
    }
    @MainActor func testCompletionDeduplicatesPersistsAndRoutesToParent() throws {
        let (c, dir, manager, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let turn: Object = ["id": "turn1", "status": "completed", "items": [["type": "agentMessage", "text": "Evidence from the worker"]]]
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": turn])
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": turn])
        XCTAssertEqual(c.pendingUpdateCount, 1)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.managerID, manager)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.sourceID, worker)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.detail, "Evidence from the worker")
        let decoded = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(c.state))
        XCTAssertEqual(decoded.sessions[1].reportedTurnID, "turn1")
        XCTAssertEqual(decoded.supervisorUpdates?.count, 1)
        c.recordCompletion(sessionID: worker, turn: ["id": "turn2", "status": "failed"])
        XCTAssertEqual(c.pendingUpdateCount, 1)
        XCTAssertEqual(c.state.supervisorUpdates?.first?.kind, "Turn failed")
        c.recordCompletion(sessionID: manager, turn: turn)
        XCTAssertEqual(c.pendingUpdateCount, 1, "Root completion must not wake itself")
    }
    @MainActor func testStandaloneCompactionKeepsResultAndPendingReport() throws {
        let (c, dir, _, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report: Object = ["id": "turn1", "status": "completed", "items": [["type": "agentMessage", "text": "FINDING: missing index"]]]
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": report])
        let pending = c.state.supervisorUpdates?.first?.id
        let revision = c.state.sessions[1].revision
        c.state.sessions[1].unread = true
        // /compact or thread/compact/start: a turn with only a compaction and an empty completed item list.
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "compact1"]])
        c.client.onNotification?("item/completed", ["threadId": "worker-thread", "turnId": "compact1", "item": ["type": "contextCompaction", "id": "c"]])
        c.client.onNotification?("thread/compacted", ["threadId": "worker-thread", "turnId": "compact1"])
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": ["id": "compact1", "status": "completed", "items": []]])
        XCTAssertEqual(c.state.sessions[1].latestOutput, "FINDING: missing index")
        XCTAssertNil(c.state.sessions[1].activeTurn)
        XCTAssertEqual(c.state.sessions[1].reportedTurnID, "turn1")
        XCTAssertTrue(c.state.sessions[1].unread, "An unseen result stays unread")
        XCTAssertEqual(c.state.sessions[1].lastOutcome, "completed")
        XCTAssertEqual(c.state.supervisorUpdates?.map(\.id), [pending!], "Compaction must not replace the unread report")
        XCTAssertEqual(c.state.supervisorUpdates?.first?.detail, "FINDING: missing index")
        XCTAssertGreaterThanOrEqual(c.state.sessions[1].revision, revision)
        // Refresh after a restart lists the compaction as the latest turn; the reported result stays current.
        c.reconcileObservedThread(["id": "worker-thread", "status": ["type": "idle"], "turns": [report, ["id": "compact1", "status": "completed", "items": [["type": "contextCompaction", "id": "c"]]]]], sessionID: worker)
        XCTAssertEqual(c.state.sessions[1].latestOutput, "FINDING: missing index")
        XCTAssertEqual(c.state.supervisorUpdates?.count, 1)
        // Compaction inside an ordinary turn still reports that turn's answer.
        c.client.onNotification?("turn/started", ["threadId": "worker-thread", "turn": ["id": "turn2"]])
        c.client.onNotification?("item/completed", ["threadId": "worker-thread", "turnId": "turn2", "item": ["type": "contextCompaction", "id": "d"]])
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": ["id": "turn2", "status": "completed", "items": [["type": "agentMessage", "text": "FINDING 2"]]]])
        XCTAssertEqual(c.state.sessions[1].latestOutput, "FINDING 2")
        XCTAssertEqual(c.state.supervisorUpdates?.last?.detail, "FINDING 2")
        XCTAssertEqual(c.state.sessions[1].reportedTurnID, "turn2")
    }
    @MainActor func testStatusOnlyReconciliationPreservesRunningTurnAndEvidence() throws {
        let (c, dir, _, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.state.sessions[1].activity = "Running"; c.state.sessions[1].activeTurn = "live-turn"
        c.state.sessions[1].latestOutput = "Live evidence"
        c.reconcileObservedThread(["id": "worker-thread", "status": ["type": "active"]], sessionID: worker)
        XCTAssertEqual(c.state.sessions[1].activeTurn, "live-turn")
        XCTAssertEqual(c.state.sessions[1].latestOutput, "Live evidence")
        XCTAssertEqual(c.state.sessions[1].activity, "Running")
    }
    @MainActor func testReparentReroutesPendingEvidenceAndGuardsRevision() throws {
        let (c, dir, manager, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        var middle = Session(projectID: "other", title: "Middle", workspace: dir.path, manager: true); middle.parentID = manager
        c.state.sessions.append(middle)
        c.enqueueUpdate(from: worker, kind: "Turn completed", detail: "Evidence")
        XCTAssertThrowsError(try c.assignManager(worker, parentID: middle.id, expectedRevision: 9))
        try c.assignManager(worker, parentID: middle.id, expectedRevision: 0)
        XCTAssertEqual(c.state.sessions[1].parentID, middle.id)
        XCTAssertTrue(c.state.supervisorUpdates!.allSatisfy { $0.managerID == middle.id })
        XCTAssertThrowsError(try c.assignManager(manager, parentID: middle.id, expectedRevision: 0))
    }
    @MainActor func testRetirementPreservesHistoryAndRejectsUnknownBusyAndAttention() throws {
        let (c, dir, manager, worker) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        c.state.sessions[1].latestOutput = "Retained evidence"
        XCTAssertThrowsError(try c.retireWorker(worker, expectedRevision: 99))
        c.state.sessions[1].activity = "Unknown"
        XCTAssertThrowsError(try c.retireWorker(worker, expectedRevision: 0))
        c.state.sessions[1].activity = "Idle"; c.state.sessions[1].activeTurn = "busy"
        XCTAssertThrowsError(try c.retireWorker(worker, expectedRevision: 0))
        c.state.sessions[1].activeTurn = nil
        c.attention = [Attention(id: "request", wireID: 1, method: "approval", params: [:], sessionID: worker, generation: 0)]
        XCTAssertThrowsError(try c.retireWorker(worker, expectedRevision: 0))
        c.attention = []; c.embeddedAttachments.insert(worker)
        c.fakeTerminals.onStop = { id in c.embeddedAttachments.remove(id) }
        try c.retireWorker(worker, expectedRevision: 0)
        XCTAssertTrue(c.state.sessions[1].archived)
        XCTAssertEqual(c.state.sessions[1].latestOutput, "Retained evidence")
        XCTAssertEqual(c.state.sessions[1].threadID, "worker-thread")
        XCTAssertThrowsError(try c.retireWorker(manager, expectedRevision: 0))
    }
    /// #406: what was being sent when ymux stopped counts as not delivered, and goes again.
    @MainActor func testInterruptedDeliveryGoesAgainAfterRestart() throws {
        let (c, dir, _, worker) = try fixture()
        defer { c.stopMaintenance(); try? FileManager.default.removeItem(at: dir) }
        c.enqueueUpdate(from: worker, kind: "Turn completed", detail: "Done")
        c.state.supervisorUpdates?[0].delivery = "sending"
        c.startMaintenance(); c.stopMaintenance()
        XCTAssertEqual(c.pendingUpdateCount, 1); XCTAssertEqual(c.state.supervisorUpdates?[0].uncertainSends, 1)
    }
}
