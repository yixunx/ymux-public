import XCTest
@testable import YmuxCore

/// #186: a lead read only the last 8,000 characters of a worker's final reply,
/// so long reports lost their opening ideas in the inbox, evidence and inspect.
final class WorkerReplyLengthTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Session, Goal) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-reply-length-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true)
        lead.threadID = "lead-thread"; lead.activity = "Idle"
        let goal = Goal(managerID: lead.id, title: "Brainstorm")
        var worker = Session(projectID: "other", title: "Worker", workspace: dir.path)
        worker.parentID = lead.id; worker.threadID = "worker-thread"; worker.goalID = goal.id
        c.state.sessions = [lead, worker]; c.state.goals = [goal]
        return (c, dir, lead, goal)
    }
    @MainActor private func call(_ c: Coordinator, _ lead: Session, _ tool: String, _ args: Object) async throws -> Object {
        let response = await c.executeTool(id: tool, params: ["threadId": lead.threadID, "callId": tool + UUID().uuidString, "tool": tool, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        XCTAssertEqual(response["success"] as? Bool, true, "\(tool): \(text)")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
    }
    private func reply(ideas: Int) -> String {
        (1...ideas).map { "IDEA \($0): " + String(repeating: "reasoning about this idea. ", count: 40) }.joined(separator: "\n\n")
    }
    @MainActor private func finish(_ c: Coordinator, turn: String, text: String) {
        c.client.onNotification?("turn/completed", ["threadId": "worker-thread", "turn": ["id": turn, "status": "completed", "items": [["type": "agentMessage", "text": text]]]])
    }

    @MainActor func testLeadReadsALongWorkerReplyWhole() async throws {
        let (c, dir, lead, goal) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let text = reply(ideas: 14)
        XCTAssertGreaterThan(text.count, 14_000); XCTAssertLessThan(text.count, Coordinator.replyLimit)
        finish(c, turn: "t1", text: text)

        XCTAssertEqual(c.state.supervisorUpdates?.first?.detail, text, "The inbox report is the whole reply")
        let workerID = c.state.sessions[1].id
        let inspected = try await call(c, lead, "ymux_inspect_session", ["session_id": workerID])
        XCTAssertEqual(inspected["latestOutput"] as? String, text)

        let evidence = object(try await call(c, lead, "ymux_read_goal", ["goal_id": goal.id])["worker_evidence"])
        let preview = try XCTUnwrap((evidence["entries"] as? [Object])?.first)
        XCTAssertEqual(preview["truncated"] as? Bool, true)
        XCTAssertTrue(string(preview["text"]).hasPrefix("IDEA 1:"), "The preview keeps the beginning")
        XCTAssertNil(preview["full_text"])
        let args = ["goal_id": goal.id, "evidence_id": string(preview["id"])]
        let single = try await call(c, lead, "ymux_read_goal", args)
        XCTAssertEqual(Set(single.keys), ["id", "revision", "evidence_id", "worker_evidence"])
        let again = try await call(c, lead, "ymux_read_goal", args)
        XCTAssertEqual(jsonText(again), jsonText(single), "An explicit lookup always returns the whole result")
        let whole = object(single["worker_evidence"])
        XCTAssertEqual((whole["entries"] as? [Object])?.first?["text"] as? String, text)
        XCTAssertNil((whole["entries"] as? [Object])?.first?["truncated"])
    }

    @MainActor func testReplyOverTheLimitKeepsBeginningAndEndAndSaysWhatWasCut() async throws {
        let (c, dir, _, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let text = reply(ideas: 40)
        XCTAssertGreaterThan(text.count, Coordinator.replyLimit)
        finish(c, turn: "t1", text: text)
        for kept in [c.state.sessions[1].latestOutput, c.state.supervisorUpdates?.first?.detail ?? "", c.state.goals?[0].workerEvidence?.first?.text ?? ""] {
            XCTAssertLessThanOrEqual(kept.count, Coordinator.replyLimit)
            XCTAssertTrue(kept.hasPrefix("IDEA 1:"))
            XCTAssertTrue(kept.hasSuffix(String(text.suffix(200))))
            XCTAssertTrue(kept.contains("ymux omitted"), "A cut reply says so")
        }
    }
}
