import XCTest
@testable import YmuxCore

@MainActor final class GoalDescriptionTests: XCTestCase {
    private func fixture(_ root: URL) throws -> (Coordinator, Session, Goal) {
        let c = try Coordinator(directory: root)
        var owner = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        owner.threadID = "fixture-lead"
        c.state.sessions = [owner]
        let goal = try c.updateGoal(managerID: owner.id, args: ["title": "Greenhouse", "detail": "Inventory the trays."])
        c.flushLedgerExports()
        return (c, owner, goal)
    }

    func testDescriptionEditRevisesTheCardToolOutputAndArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, owner, goal) = try fixture(root)
        let original = try XCTUnwrap(c.goalLedger(goal.id).first)
        let archiveURL = try XCTUnwrap(c.goalLedgerURL(goal.id))
        let originalArchive = try String(contentsOf: archiveURL, encoding: .utf8)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let detail = "Water the **seedlings**."
        _ = try c.updateGoal(managerID: owner.id, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                        "detail": detail, "ledger_message": "The plan is ready."], now: now)
        let edited = try XCTUnwrap(c.goalLedger(goal.id).first)
        XCTAssertEqual(edited.id, original.id)
        XCTAssertEqual(edited.createdAt, original.createdAt)
        XCTAssertEqual(edited.body, detail)
        XCTAssertEqual(edited.editedAt, now)
        XCTAssertEqual(edited.revision, 1)

        let response = await c.executeTool(id: "ledger", params: ["threadId": owner.threadID, "callId": "read-ledger",
                                      "tool": "ymux_read_goal_ledger", "arguments": ["goal_id": goal.id]])
        let body = try XCTUnwrap((response["contentItems"] as? [Object])?.first?["text"] as? String)
        XCTAssertEqual(response["success"] as? Bool, true, body)
        let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? Object)
        let entry = try XCTUnwrap((page["entries"] as? [Object])?.first)
        let timestamp = ISO8601DateFormatter().string(from: now)
        XCTAssertEqual(entry["id"] as? String, original.id)
        XCTAssertEqual(entry["kind"] as? String, "description")
        XCTAssertEqual(entry["markdown"] as? String, detail)
        XCTAssertEqual(entry["edited_at"] as? String, timestamp)
        XCTAssertTrue(entry["modified_by"] is NSNull)

        c.flushLedgerExports()
        let archive = try String(contentsOf: archiveURL, encoding: .utf8)
        XCTAssertTrue(archive.hasPrefix(originalArchive))
        XCTAssertTrue(archive.contains("## Goal description edited · \(timestamp)\n\n\(detail)"))
        XCTAssertFalse(archive.contains("by you"))
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("ymux.sqlite")).goals?.first?.ledgerEntries?.first, edited)
    }

    func testSameDetailLeavesTheEntryAndArchiveUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, owner, goal) = try fixture(root)
        let updated = try c.updateGoal(managerID: owner.id, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                                  "detail": "Water the trays."])
        c.flushLedgerExports()
        let entries = c.goalLedger(goal.id)
        let archiveURL = try XCTUnwrap(c.goalLedgerURL(goal.id))
        let archive = try Data(contentsOf: archiveURL)
        c.ledgerEntryChanged = { _, _ in XCTFail("An unchanged description emitted an edit") }
        _ = try c.updateGoal(managerID: owner.id, args: ["goal_id": goal.id, "expected_revision": updated.revision,
                                                        "detail": updated.detail], now: updated.updatedAt.addingTimeInterval(60))
        c.flushLedgerExports()
        XCTAssertEqual(c.goalLedger(goal.id), entries)
        XCTAssertEqual(try Data(contentsOf: archiveURL), archive)
    }

    func testAnOlderCardKeepsTheOriginalRequestUntilDetailChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let goal: Goal
        let status = "Tray inventory complete."
        do {
            let (c, _, original) = try fixture(root)
            goal = original
            // Older agents could put a status summary in detail while the card kept the request.
            c.state.goals?[0].detail = status
            try c.persist()
            c.flushLedgerExports()
        }
        let reopened = try Coordinator(directory: root)
        let original = try XCTUnwrap(goal.ledgerEntries?.first)
        XCTAssertEqual(reopened.goalLedger(goal.id).first, original)

        let unchanged = try reopened.updateGoal(managerID: goal.managerID, args: ["goal_id": goal.id,
            "expected_revision": goal.revision, "detail": status])
        XCTAssertEqual(reopened.goalLedger(goal.id).first, original)

        let revised = try reopened.updateGoal(managerID: goal.managerID, args: ["goal_id": goal.id,
            "expected_revision": unchanged.revision, "detail": "Water the trays."])
        let edited = try XCTUnwrap(revised.ledgerEntries?.first)
        XCTAssertEqual(edited.id, original.id)
        XCTAssertEqual(edited.body, revised.detail)
        XCTAssertNotNil(edited.editedAt)
        reopened.flushLedgerExports()
    }
}
