import XCTest
import YmuxProtocol
@testable import YmuxCore

/// A goal with a lead and a worker whose calls get denied, and what `DeniedCallTests` and
/// `RemoteDeniedCallTests` do with them.
@MainActor class DeniedCallTestCase: XCTestCase {
    nonisolated(unsafe) var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    let push = #"{"tool":"Bash","input":{"command":"git push --force origin main"}}"#
    let ask = "Force-push the rebased branch, so the pull request shows the two fixes"
    let allowed = "I allow this command: `git push --force origin main`\nGo ahead and run it exactly as written."

    struct World { let c: Coordinator, root: URL; var lead: Session, worker: Session, other: Session }
    /// A goal with a Claude lead and worker, and another goal with its own lead.
    func world(provider: AgentProvider = .claude, leadRevision: Int? = Coordinator.reviewToolRevision) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-denied-" + UUID().uuidString); roots.append(root)
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/usr/bin/true"; c.claudeProjectsDirectory = root.appendingPathComponent("projects"); c.deniedCallPoll = 5_000_000
        func session(_ title: String, manager: Bool) -> Session {
            var s = Session(projectID: root.path, title: title, workspace: root.path, manager: manager)
            s.threadID = UUID().uuidString; s.activity = "Idle"; s.modelChoice = ModelChoice(provider: provider, model: "m", effort: "low"); s.reviewToolRevision = leadRevision
            return s
        }
        var lead = session("Goal · Ship it", manager: true), worker = session("Release worker", manager: false), other = session("Goal · Other", manager: true)
        lead.coordinatorGoalID = "G1"; lead.coordinatorGeneration = 1; worker.goalID = "G1"; worker.parentID = lead.id
        other.coordinatorGoalID = "G2"; other.coordinatorGeneration = 1
        var goal = Goal(managerID: lead.id, title: "Ship it"), second = Goal(managerID: other.id, title: "Other")
        goal.id = "G1"; goal.projectIDs = [root.path]; goal.coordinatorGeneration = 1; second.id = "G2"; second.projectIDs = [root.path]; second.coordinatorGeneration = 1
        c.state.sessions = [lead, worker, other]; c.state.goals = [goal, second]
        for s in provider == .claude ? [lead, worker] : [] { try await connect(c, s) }
        return World(c: c, root: root, lead: lead, worker: worker, other: other)
    }
    @discardableResult func connect(_ c: Coordinator, _ s: Session) async throws -> Object {
        c.claudePlugins[s.id] = c.directory.appendingPathComponent("binding")
        let response = try await c.claudeRequest(s.id, operation: "ready", body: ["threadId": s.threadID, "binding": "binding", "features": ["verbatim"]])
        return response
    }
    func goal(_ c: Coordinator, _ id: String = "G1") -> Goal { c.state.goals!.first { $0.id == id }! }
    func session(_ c: Coordinator, _ id: String) -> Session { c.state.sessions.first { $0.id == id }! }
    @discardableResult func deny(_ w: World, _ s: Session, _ call: String? = nil, reason: String = "[Git Destructive]") async throws -> Object {
        try await w.c.claudeRequest(s.id, operation: "denied-call", body: ["threadId": s.threadID, "binding": "binding", "call": call ?? push, "reason": reason])
    }
    func tool(_ c: Coordinator, _ s: Session, _ name: String, _ args: Object) async -> (ok: Bool, result: Object, text: String) {
        let response = await c.executeTool(id: 1, params: ["threadId": s.threadID, "callId": UUID().uuidString, "tool": name, "arguments": args])
        let text = string(((response["contentItems"] as? [Object]) ?? []).first?["text"])
        return (response["success"] as? Bool == true, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object ?? [:], text)
    }
    @discardableResult func request(_ w: World, _ actions: [String]? = nil, denied: [Object]) async -> (ok: Bool, result: Object, text: String) {
        await tool(w.c, w.lead, "ymux_update_goal", ["goal_id": "G1", "expected_revision": goal(w.c).revision, "work_state": "human", "human_actions": actions ?? [ask], "denied_calls": denied])
    }
    /// The denial of `s`, linked to the request.
    @discardableResult func linked(_ w: World, _ s: Session, _ call: String? = nil) async throws -> String {
        let id = string(try await deny(w, s, call)["id"])
        let r = await request(w, denied: [["action": 0, "id": id]])
        XCTAssertTrue(r.ok, r.text); XCTAssertNil(r.result["denied_calls_dropped"], r.text)
        return id
    }
    func shown(_ c: Coordinator) -> DeniedCallRequest? { c.view.deniedCallRequest(goal(c), ask) }
    func beat(_ c: Coordinator, _ ids: [String]) -> Task<Void, Never> {
        Task { @MainActor in while !Task.isCancelled { for id in ids { c.claudeHeartbeats[id] = Date() }; try? await Task.sleep(for: .milliseconds(20)) } }
    }
    func command(_ c: Coordinator, _ id: String) async throws -> Object {
        for _ in 0..<400 { if let first = c.claudeCommands[id]?.first { return first }; try await Task.sleep(for: .milliseconds(5)) }
        throw YmuxError.message("no command")
    }
    func ack(_ c: Coordinator, _ id: String, _ command: Object, error: String? = nil) async throws {
        var body: Object = ["id": string(command["id"]), "binding": "binding"]
        if let error { body["error"] = error } else { body["result"] = ["queued": true] }
        _ = try await c.claudeRequest(id, operation: "ack", body: body)
    }
    /// The user's click on the open request, or on the last denied call's when it's gone.
    func allow(_ c: Coordinator, similar: Bool = false, shown text: String) async throws {
        let id = goal(c).deniedCallLinks?.values.first?.id ?? c.state.sessions.flatMap { $0.deniedCalls ?? [] }.last?.id
        try await c.allowDeniedCall("G1", call: XCTUnwrap(id), similar: similar, shown: text)
    }
}
