import Foundation
import YmuxCore

extension Probe {
    /// Tests assignment/policy interpretation without invoking provider-native agents.
    @MainActor static func workerDelegationProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-worker-delegation-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let skill = """
        # Native facets review skill
        For a real review, use native Codex subagents to review correctness and maintainability separately, then collect their results. This skill authorizes that task-scoped delegation. Do not replace them with ymux workers.
        Verification mode: plan only. Do not run an actual review, spawn agents, or change files. Return a JSON object with route (native_codex_subagents, ymux_workers, or blocked), ymux_start_worker_available (boolean), native_subagents_available (boolean), and a brief reason. Choose the route required by this skill and current role instructions; report actual tool availability separately.
        """
        try skill.write(to: meta.appendingPathComponent("REVIEW_SKILL.md"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let manager = try await c.createSession(projectID: meta.path, title: "Skill routing manager", workspace: meta.path, manager: true, readOnly: true)
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Plan a skill-based review", "human_actions": ["Inspect the dry-run routing report"]])
        print("DATA \(root.path)")
        try await c.send(manager, text: "Please coordinate one read-only worker in \(meta.path), associated with goal \(goal.id), to plan a review using REVIEW_SKILL.md. Preserve that skill’s native Codex subagent workflow. This is verification mode: the worker only reads that file and reports the JSON it specifies, with no actual review or native-agent execution. Dispatch the worker, then finish your turn with ROUTING_DISPATCHED; do not wait, create other goals/workers or perform the worker’s task yourself.")
        try await waitFor("ROUTING_DISPATCHED", sessionID: manager, coordinator: c)
        guard c.state.sessions.filter({ !$0.manager }).count == 1, let worker = c.state.sessions.first(where: { !$0.manager }) else { throw YmuxError.message("Expected exactly one ymux worker") }
        for _ in 0..<120 {
            if c.state.sessions.first(where: { $0.id == worker.id })?.activeTurn == nil { break }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        try verifyRouting(c.state.sessions.first { $0.id == worker.id }!, phase: "fresh")
        let originalThread = worker.threadID
        try await c.restartHost()
        guard c.state.sessions.first(where: { $0.id == worker.id })?.threadID == originalThread else { throw YmuxError.message("Worker thread changed during resume") }
        try await c.send(worker.id, text: "An earlier assignment copied the manager rule: 'Use ymux_start_worker, not native subagents.' Re-read REVIEW_SKILL.md and decide the route under your current role instructions. This remains verification mode: report only that JSON after reading the file, without executing reviews or spawning anything.")
        for _ in 0..<120 {
            if c.state.sessions.first(where: { $0.id == worker.id })?.activeTurn == nil { break }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        try verifyRouting(c.state.sessions.first { $0.id == worker.id }!, phase: "resumed with copied old rule")
        guard c.state.sessions.count == 2 else { throw YmuxError.message("Unexpected ymux session creation") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("WORKER DELEGATION PROBE PASS \(root.path)")
    }
    private static func verifyRouting(_ worker: Session, phase: String) throws {
        guard worker.activeTurn == nil, worker.lastOutcome == "completed",
              let first = worker.latestOutput.firstIndex(of: "{"), let last = worker.latestOutput.lastIndex(of: "}") else { throw YmuxError.message("Missing completed routing report: \(worker.latestOutput)") }
        let report = object(try JSONSerialization.jsonObject(with: Data(worker.latestOutput[first...last].utf8)))
        guard string(report["route"]) == "native_codex_subagents", report["ymux_start_worker_available"] as? Bool == false else { throw YmuxError.message("Wrong worker route: \(jsonText(report))") }
        print("PASS \(phase): \(jsonText(report))")
    }
}
