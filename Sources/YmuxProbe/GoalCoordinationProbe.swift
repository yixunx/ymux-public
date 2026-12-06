import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalCoordinationProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-coordination-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        try "import time\ntime.sleep(90)\nprint('LONG_GOAL_EVIDENCE')\n".write(to: meta.appendingPathComponent("slow_fixture.py"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA \(root.path)")
        let front: String
        front = try await c.createSession(projectID: meta.path, title: "Available front manager", workspace: meta.path, manager: true, readOnly: true)
        let long = try c.updateGoal(managerID: front, args: ["title": "Long verification", "detail": "Isolated read-only fixture. Wait for the existing worker's LONG_GOAL_EVIDENCE, acknowledge its completion message, then record that evidence and set work_state=human with human_actions=[Review the result and mark done or reply]. No other work is authorized.", "human_actions": ["Await fixture routing"], "artifacts": [["title": "Preserved link", "url": "https://example.com/fixture"]]])
        let fast = try c.updateGoal(managerID: front, args: ["title": "Quick cost question", "human_actions": ["Await fixture routing"]])
        let worker = try await c.createSession(projectID: meta.path, title: "Slow verification", workspace: meta.path, manager: false, readOnly: true, parentID: front)
        try c.assignGoal(worker, goalID: long.id, managerID: front, expectedRevision: 0)
        try await c.send(worker, text: "Run python3 slow_fixture.py exactly once in this workspace, wait for completion, then reply with its output only. This is an isolated 90-second timing fixture. Do no other work.", caller: "manager:" + front, expectedRevision: c.state.sessions.first { $0.id == worker }!.revision)
        let longCoordinator = try await c.delegateGoal(long.id, expectedRevision: c.state.goals!.first { $0.id == long.id }!.revision)
        try c.sendGoalMessage(long.id, text: "The only required work is already running in worker \(worker). Acknowledge this message, inspect once and wait for its completion. After LONG_GOAL_EVIDENCE, clear the resolved action, record that evidence and set work_state=human with human_actions=[Review the result and mark done or reply]. Do not start another worker.")
        var usage: [Object] = []
        let notification = c.client.onNotification
        c.client.onNotification = { method, params in
            notification?(method, params)
            if method.contains("tokenUsage") { usage.append(["method": method, "params": params]) }
        }
        c.startMaintenance()
        let routedAt = Date()
        try await c.send(front, text: "Routing test. Delegate my existing goal \(fast.id) to its dedicated coordinator using the tool, then message that goal: 'Calculate 3 times 7, acknowledge the inbox message, keep the goal active with human_actions [Review the 21-unit estimate], update the goal using its current revision, and reply FAST_GOAL_21. Do not run shell commands or create workers.' Return FRONT_ROUTED immediately after routing; do not wait for the goal or inspect unrelated work.")
        try await waitFor("FRONT_ROUTED", sessionID: front, coordinator: c)
        let frontDelay = Date().timeIntervalSince(routedAt)
        guard let quick = c.state.goals?.first(where: { $0.id == fast.id }), quick.managerID != front else { throw YmuxError.message("Front manager did not delegate") }
        try await waitFor("FAST_GOAL_21", sessionID: quick.managerID, coordinator: c)
        let responseDelay = Date().timeIntervalSince(routedAt)
        guard c.state.sessions.first(where: { $0.id == worker })?.activeTurn != nil,
              c.state.sessions.first(where: { $0.id == longCoordinator })?.activeTurn != nil,
              c.state.sessions.first(where: { $0.id == front })?.activeTurn == nil else { throw YmuxError.message("Independent goal did not respond while long goal was busy and front idle") }
        print("PASS independent response while long worker/coordinator remain busy; front returned in \(frontDelay)s, response in \(responseDelay)s")
        let frontRevision = c.state.sessions.first { $0.id == front }!.revision
        let directAt = Date()
        try c.sendGoalMessage(fast.id, text: "Direct follow-up: revise the estimate to 4 times 7. Acknowledge this message, replace the action with Review the 28-unit estimate, update the goal at its current revision, and reply DIRECT_GOAL_28. Keep active; no other work.")
        try await waitFor("DIRECT_GOAL_28", sessionID: quick.managerID, coordinator: c)
        let directDelay = Date().timeIntervalSince(directAt)
        guard c.state.sessions.first(where: { $0.id == front })?.revision == frontRevision,
              c.state.goals?.first(where: { $0.id == fast.id })?.coordinatorResult?.contains("DIRECT_GOAL_28") == true else { throw YmuxError.message("Direct goal message occupied the front or failed to publish result") }
        print("PASS goal-addressed follow-up bypasses front; response \(directDelay)s")
        try await awaitCondition("long goal returns for review", timeout: 180) { c.state.goals?.first(where: { $0.id == long.id })?.workState == "human" && c.state.goals?.first(where: { $0.id == long.id })?.completionEvidence.contains("LONG_GOAL_EVIDENCE") == true }
        try await awaitCondition("coordinators idle", timeout: 90) { c.state.sessions.allSatisfy { $0.activeTurn == nil } }
        c.stopMaintenance()
        let identities = c.state.sessions.map { ($0.id, $0.threadID) }
        try await c.restartHost()
        guard identities.allSatisfy({ id, thread in c.state.sessions.contains { $0.id == id && $0.threadID == thread } }),
              c.state.goals?.first(where: { $0.id == long.id })?.artifacts == long.artifacts else { throw YmuxError.message("Restart changed stable identities or artifacts") }
        c.startMaintenance()
        try c.sendGoalMessage(fast.id, text: "After restart, acknowledge this message, keep the current next step and update this goal at its current revision. Reply RESUMED_GOAL_OK; no other work.")
        try await waitFor("RESUMED_GOAL_OK", sessionID: quick.managerID, coordinator: c)
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        let metrics: Object = ["front_return_seconds": frontDelay, "parallel_response_seconds": responseDelay, "direct_response_seconds": directDelay, "usage_events": usage]
        try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("metrics.json"))
        print("PASS stable goal/session/thread identities and resumable messages after private host restart; token usage events \(usage.count)")
        print("GOAL COORDINATION PROBE PASS \(root.path)")
    }
}
