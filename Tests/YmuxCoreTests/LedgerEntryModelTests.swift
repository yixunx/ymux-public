import XCTest
import YmuxProtocol
@testable import YmuxCore

/// A discussion post keeps the model its agent had when it posted: changing the lead's model
/// later labels only later posts with the new one, and a post from before models were recorded
/// has none rather than the session's current model.
final class LedgerEntryModelTests: XCTestCase {
    private let modelA = ModelChoice(provider: .claude, model: "model-a", effort: "low")
    private let modelB = ModelChoice(provider: .claude, model: "model-b", effort: "high")

    /// What `changeModel` does to a session of the same provider.
    @MainActor private func switchModel(_ c: Coordinator, _ id: String, to choice: ModelChoice) throws {
        let i = try XCTUnwrap(c.state.sessions.firstIndex { $0.id == id })
        c.state.sessions[i].modelChoice = choice; c.state.sessions[i].revision += 1
        try c.persist("session.model_changed")
    }

    @MainActor func testLeadPostsKeepTheirModelAcrossAModelChangeAndARestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-model-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var first: Coordinator? = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true)
        lead.modelChoice = modelA
        first!.state.sessions = [lead]
        let goal = try first!.updateGoal(managerID: lead.id, args: ["title": "Label posts", "ledger_message": "Posted with A"])
        // A post from before models were recorded, as a stored row decodes it.
        let legacyJSON = #"{"id":"legacy-post","author":"Lead","authorID":"\#(lead.id)","kind":"message","body":"Posted long ago","actions":[],"createdAt":0}"#
        let legacy = try JSONDecoder().decode(GoalLedgerEntry.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.model)
        first!.state.goals![0].ledgerEntries!.insert(legacy, at: 1)
        try first!.persist()

        try switchModel(first!, lead.id, to: modelB)
        let revision = first!.state.goals![0].revision
        _ = try first!.updateGoal(managerID: lead.id, args: ["goal_id": goal.id, "expected_revision": revision, "ledger_message": "Posted with B"])
        first!.flushSaves()
        first = nil

        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.sessions.first?.modelChoice, modelB, "The lead now has B")
        let posts = restored.goalLedger(goal.id).filter { $0.authorID == lead.id }
        XCTAssertEqual(posts.map(\.body), ["Posted long ago", "Posted with A", "Posted with B"])
        XCTAssertEqual(posts.map(\.model), [nil, "model-a", "model-b"], "Each post keeps the model it was written with; the old one gets none, not B")
        XCTAssertNil(restored.goalLedger(goal.id).first { $0.kind == "description" }?.model)
    }

    @MainActor func testAutomaticPostsAndRequestsAreLabeledToo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-model-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var lead = Session(projectID: "meta", title: "Lead", workspace: dir.path, manager: true)
        lead.modelChoice = modelA
        var defaultModel = Session(projectID: "meta", title: "Default", workspace: dir.path, manager: true)
        defaultModel.modelChoice = nil
        c.state.sessions = [lead, defaultModel]
        // A request without a message gets ymux's "Actions awaiting your response" post, by the lead.
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Ask", "work_state": "human", "human_actions": ["Review it"]])
        XCTAssertEqual(c.goalLedger(goal.id).last?.body, "Actions awaiting your response")
        XCTAssertEqual(c.goalLedger(goal.id).last?.model, "model-a")
        let other = try c.updateGoal(managerID: defaultModel.id, args: ["title": "Default", "ledger_message": "On the default model"])
        XCTAssertNil(c.goalLedger(other.id).last?.model, "No model choice means no label, as before")
    }

    @MainActor func testGoalManagerAnswersKeepTheirModel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-model-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager-thread"
        manager.modelChoice = modelA
        c.state.sessions = [manager]
        c.recordDiscussionReply(manager.id, turn: ["id": "t1", "items": [["type": "agentMessage", "text": "Answer with A"]]])
        try switchModel(c, manager.id, to: modelB)
        c.recordDiscussionReply(manager.id, turn: ["id": "t2", "items": [["type": "agentMessage", "text": "Answer with B"]]])
        XCTAssertEqual(c.managerDiscussion.map(\.body), ["Answer with A", "Answer with B"])
        XCTAssertEqual(c.managerDiscussion.map(\.model), ["model-a", "model-b"])
        try c.persist(); c.flushSaves()
        let saved = try StoreReadback.snapshot(dir.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.managerDiscussion?.entries.map(\.model), ["model-a", "model-b"])
    }

    /// A remote host's posts reach this Mac with their model; an older host's arrive without one.
    func testTheWireCarriesTheModel() throws {
        var entry = GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "message", body: "Hi")
        entry.model = "model-a"
        let encoded = try JSONEncoder().encode(HostService.wireEntry(entry))
        let decoded = try JSONDecoder().decode(HostAPI.Entry.self, from: encoded)
        XCTAssertEqual(decoded.model, "model-a")
        XCTAssertEqual(HostWorkspaceMapping.ledgerEntry(decoded).model, "model-a")
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        older["model"] = nil
        let olderEntry = try JSONDecoder().decode(HostAPI.Entry.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(HostWorkspaceMapping.ledgerEntry(olderEntry).model)
    }
}
