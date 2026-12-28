import XCTest
@testable import YmuxCore

final class SharedInteractionTests: XCTestCase {
    func testLegacyHumanAndManagerOwnershipDoNotLockWorkers() throws {
        let original = Session(projectID: "beta", title: "Existing worker", workspace: "/tmp")
        for legacyOwner in ["human", "manager"] {
            var value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as! Object
            value["controller"] = legacyOwner; value["revision"] = 7
            let loaded = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: value))
            XCTAssertEqual(loaded.id, original.id)
            for caller in ["human", "manager"] {
                XCTAssertNoThrow(try ControlPolicy.validate(session: loaded, expectedRevision: 7, caller: caller))
                XCTAssertThrowsError(try ControlPolicy.validate(session: loaded, expectedRevision: 6, caller: caller))
            }
        }
    }
    func testSharedInteractionKeepsManagerScopeAndBusyGuards() {
        var worker = Session(projectID: "beta", title: "Worker", workspace: "/tmp")
        for activity in ["Running", "Unknown", "Creating"] {
            worker.activity = activity
            for caller in ["manager", "human"] {
                XCTAssertThrowsError(try ControlPolicy.validate(session: worker, expectedRevision: 0, caller: caller))
            }
        }
        worker.activity = "Idle"; worker.archived = true
        XCTAssertThrowsError(try ControlPolicy.validate(session: worker, expectedRevision: 0, caller: "manager"))
        let manager = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        XCTAssertThrowsError(try ControlPolicy.validate(session: manager, expectedRevision: 0, caller: "manager"))
        XCTAssertNoThrow(try ControlPolicy.validate(session: manager, expectedRevision: 0, caller: "human"))
    }
    @MainActor func testDirectTerminalInputAllowsManagerFollowUpAndRefreshesIntent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var worker = Session(projectID: "beta", title: "Worker", workspace: "/tmp")
        worker.threadID = "thread"; worker.intent = "Old manager instruction"
        c.state.sessions = [worker]; c.embeddedAttachments.insert(worker.id)
        c.client.onNotification?("turn/started", ["threadId": "thread", "turn": ["id": "direct-turn"]])
        let message: Object = ["threadId": "thread", "turnId": "direct-turn", "item": ["type": "userMessage", "id": "input-1", "content": [["type": "text", "text": "New human instruction"]]]]
        c.client.onNotification?("item/started", message)
        let revision = c.state.sessions[0].revision
        XCTAssertGreaterThan(revision, worker.revision)
        XCTAssertEqual(c.state.sessions[0].intent, "New human instruction")
        c.client.onNotification?("item/started", message)
        XCTAssertEqual(c.state.sessions[0].revision, revision)
        c.client.onNotification?("turn/completed", ["threadId": "thread", "turn": ["id": "direct-turn", "status": "completed"]])
        XCTAssertNoThrow(try ControlPolicy.validate(session: c.state.sessions[0], expectedRevision: revision, caller: "manager"))
        XCTAssertThrowsError(try ControlPolicy.validate(session: c.state.sessions[0], expectedRevision: worker.revision, caller: "manager"))
        XCTAssertEqual(c.sessionInfo(c.state.sessions[0])["interactionMode"] as? String, "shared")
        XCTAssertTrue(c.embeddedAttachments.contains(worker.id))
    }
    @MainActor func testTerminalSteeringUpdatesIntentWithoutNewTurn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var worker = Session(projectID: "beta", title: "Worker", workspace: "/tmp")
        worker.threadID = "thread"; worker.activeTurn = "running"; worker.activity = "Running"
        c.state.sessions = [worker]
        c.client.onNotification?("item/started", ["threadId": "thread", "turnId": "running", "item": ["type": "userMessage", "content": [["type": "text", "text": "Change direction"]]]])
        XCTAssertEqual(c.state.sessions[0].intent, "Change direction")
        XCTAssertEqual(c.state.sessions[0].revision, 1)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "running")
    }
    @MainActor func testResumedManagersReceiveCurrentSharedInteractionPolicy() {
        var manager = Session(projectID: "meta", title: "Existing manager", workspace: "/tmp", manager: true)
        manager.threadID = "saved-thread"
        let params = Coordinator.resumeParameters(manager)
        XCTAssertEqual(params["threadId"] as? String, "saved-thread")
        XCTAssertTrue((params["developerInstructions"] as? String)?.contains("Human and manager share worker sessions: direct human terminal interaction never requires takeover or handback") == true)
        XCTAssertTrue((params["developerInstructions"] as? String)?.contains(manager.id) == true)
        let worker = Session(projectID: "beta", title: "Worker", workspace: "/tmp")
        XCTAssertTrue(string(Coordinator.resumeParameters(worker)["developerInstructions"]).contains("ymux worker"))
    }
}
