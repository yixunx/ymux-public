import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goals-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        for name in ["meta", "work"] { try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let ui = WorkspaceUIState(model: c)  // the selection a window would have
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let meta = projects.appendingPathComponent("meta").path, work = projects.appendingPathComponent("work").path
        let manager = try await c.createSession(projectID: meta, title: "Goal manager", workspace: meta, manager: true, readOnly: true)
        ui.selectedID = manager; c.startMaintenance()
        try await c.send(manager, text: "Integration test in private scratch projects. Create one ymux goal titled Worker evidence, detail 'After the associated worker completes, record its GOAL_EVIDENCE_12 output as completion_evidence, add human action Review evidence and mark done, and clear external checks. No additional work is needed.' Start one read-only worker in project/workspace \(work), associate this goal with goal_id, instruction 'Run /bin/sleep 8, then reply exactly GOAL_EVIDENCE_12. Do no other work.' Return INITIAL_DISPATCH_12 promptly while it runs, without waiting or marking completion. Later goal reconciliation should update only this goal from its worker evidence.")
        try await awaitCondition("goal worker created", timeout: 180) { c.state.sessions.contains { !$0.manager && $0.goalID != nil } }
        let worker = c.state.sessions.first { !$0.manager && $0.goalID != nil }!
        let goalID = worker.goalID!
        try await awaitCondition("automatic completion reconciliation", timeout: 180) {
            c.state.goals?.contains { $0.id == goalID && $0.completionEvidence.contains("GOAL_EVIDENCE_12") && !$0.humanActions.isEmpty } == true && c.state.sessions.first { $0.id == manager }?.activity == "Idle"
        }
        guard c.state.receipts.contains(where: { $0.sessionID == manager && $0.detail.hasPrefix("ymux goal reconciliation") }), ui.selectedID == manager else { throw YmuxError.message("Goal completion did not wake manager or stole focus") }
        print("PASS real manager goal tools, associated worker completion → automatic bounded review → visible human next action; focus preserved")
        try c.setGoalStatus(goalID, status: "done")
        guard c.state.sessions.first(where: { $0.id == worker.id })?.archived == true else { throw YmuxError.message("Mark done did not archive idle worker") }
        try await c.restartHost() // Archived workers now have Unknown status and must reconcile before reuse.
        let originalThread = worker.threadID
        try await c.send(manager, text: "Create a new goal titled Reuse evidence, detail 'When the worker finishes, record REUSED_EVIDENCE_12 as completion_evidence and human action Review reuse evidence, keeping active for human closure. No further work.' Use ymux_reuse_worker to reuse your archived worker \(worker.id) for this goal; inspect its current revision first. Send it 'Reply REUSED_EVIDENCE_12 only, no tools.' Return promptly; the goal review will collect results.")
        try await awaitCondition("reuse result recorded", timeout: 180) {
            c.state.goals?.contains { $0.title == "Reuse evidence" && $0.completionEvidence.contains("REUSED_EVIDENCE_12") } == true && c.state.sessions.first { $0.id == manager }?.activity == "Idle"
        }
        guard let reused = c.state.sessions.first(where: { $0.id == worker.id }), reused.threadID == originalThread, reused.readOnly, !reused.archived else { throw YmuxError.message("Reuse lost identity or permissions") }
        let resumed = try await c.client.call("thread/resume", ["threadId": reused.threadID, "cwd": reused.workspace])
        guard string(object(resumed["sandbox"])["type"]) == "readOnly", string(resumed["approvalPolicy"]) == "on-request" else { throw YmuxError.message("Provider permissions changed on reuse: " + jsonText(["sandbox": resumed["sandbox"] ?? NSNull(), "approvalPolicy": resumed["approvalPolicy"] ?? NSNull()])) }
        print("PASS human Mark done archives worker; actual manager reconciles/reuses its archived conversation after host restart, retaining read-only permissions")
        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(120))
        let external = try c.updateGoal(managerID: manager, args: ["title": "External check", "detail": "When due, inspect session \(worker.id). If its latest output contains REUSED_EVIDENCE_12, clear external_checks, set completion_evidence CHECKED_EVIDENCE_12 and human action Review check, keeping active for human closure. No other work.", "external_checks": [["condition": "Worker evidence available", "check_method": "Use ymux_inspect_session on \(worker.id) and check latestOutput for REUSED_EVIDENCE_12", "next_check_at": future]]])
        // Simulate an overdue persisted schedule, avoiding a minute-long wall-clock wait.
        let index = c.state.goals!.firstIndex { $0.id == external.id }!
        c.state.goals?[index].checks[0].nextCheck = Date().addingTimeInterval(-1); try c.persist("probe.check_overdue")
        try await awaitCondition("due check reconciled", timeout: 180) {
            c.state.goals?.contains { $0.id == external.id && $0.completionEvidence.contains("CHECKED_EVIDENCE_12") && $0.checks.isEmpty } == true && c.state.sessions.first { $0.id == manager }?.activity == "Idle"
        }
        print("PASS overdue external check wakes manager once, reads actual evidence and records human action")
        let snoozed = try c.updateGoal(managerID: manager, args: ["title": "Snooze verification", "detail": "When resumed, set human_actions to Choose a launch date. Do not delegate or do other work."])
        try c.setGoalStatus(snoozed.id, status: "snoozed", until: Date().addingTimeInterval(600))
        let receipts = c.state.receipts.count
        try await Task.sleep(nanoseconds: 3_000_000_000)
        guard c.state.receipts.count == receipts else { throw YmuxError.message("Snoozed goal triggered work") }
        try c.setGoalStatus(snoozed.id, status: "active")
        try await awaitCondition("resumed goal clarified", timeout: 180) {
            c.state.goals?.contains { $0.id == snoozed.id && $0.humanActions.contains(where: { $0.lowercased().contains("launch date") }) } == true && c.state.sessions.first { $0.id == manager }?.activity == "Idle"
        }
        print("PASS snoozed goal stays quiet; explicit resume wakes responsible manager")
        c.stopMaintenance()
        let savedIDs = Set(c.state.goals!.map(\.id)); let savedThread = c.state.sessions.first { $0.id == manager }!.threadID
        try await c.restartHost()
        guard Set(c.state.goals!.map(\.id)) == savedIDs, c.state.sessions.first(where: { $0.id == manager })?.threadID == savedThread else { throw YmuxError.message("Reconnect lost goals or manager identity") }
        for goal in c.state.goals ?? [] { try c.setGoalStatus(goal.id, status: "done") }
        try c.persist("probe.goals_completed")
        print("GOAL PROBE PASS \(root.path)")
    }
}
