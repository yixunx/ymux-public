import Foundation
import YmuxCore

extension Probe {
    @MainActor static func externalWaitProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-external-wait-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let status = meta.appendingPathComponent("build-status.txt")
        try Data("PENDING_20\n".utf8).write(to: status)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let manager = try await c.createSession(projectID: meta.path, title: "External wait verifier", workspace: meta.path, manager: true, readOnly: true)
        try await c.send(manager, text: "Reply EXTERNAL_CHECK_BASELINE_20 only; no tools or other work.")
        try await waitFor("EXTERNAL_CHECK_BASELINE_20", sessionID: manager, coordinator: c)
        c.acknowledge(manager)
        let firstDue = Date().addingTimeInterval(65)
        let method = "Read the existing file at \(status.path). PENDING_20 means still waiting; READY_EVIDENCE_20 means the condition has finished."
        let goal = try c.updateGoal(managerID: manager, args: [
            "title": "Wait for external build",
            "detail": "Private verification of an observable external condition. You may do this brief status-file read yourself; no implementation or delegation is needed. When due, actually read the file named in check_method. If PENDING_20, keep completion_evidence and human_actions empty, retain the same external condition/method with next_check_at at least 65 seconds in the future, and tell the user EXTERNAL_STILL_PENDING_20. If READY_EVIDENCE_20, clear external_checks, record that exact observed value as completion_evidence, add human action Review the ready build evidence, and tell the user EXTERNAL_WAIT_FINISHED_20. Do not modify the file or mark the goal done. No other work.",
            "external_checks": [["condition": "External build becomes ready", "check_method": method, "next_check_at": ISO8601DateFormatter().string(from: firstDue)]]])
        let other = try c.updateGoal(managerID: manager, args: ["title": "Unrelated waiting decision", "human_actions": ["Choose a date"]])
        func reviews() -> [ActionReceipt] { c.state.receipts.filter { $0.sessionID == manager && $0.detail.hasPrefix("ymux goal reconciliation") } }
        c.startMaintenance()
        print("WAIT first natural due time \(ISO8601DateFormatter().string(from: firstDue)) root \(root.path)")
        try await awaitCondition("pending external condition rescheduled", timeout: 240) {
            guard let saved = c.state.goals?.first(where: { $0.id == goal.id }), let check = saved.checks.first else { return false }
            return saved.revision > goal.revision && check.nextCheck > firstDue && c.state.sessions.first(where: { $0.id == manager })?.activity == "Idle"
        }
        let pending = c.state.goals!.first { $0.id == goal.id }!
        guard reviews().count == 1, reviews()[0].time >= goal.checks[0].nextCheck,
              pending.completionEvidence.isEmpty, pending.humanActions.isEmpty,
              c.state.sessions.first(where: { $0.id == manager })!.latestOutput.contains("EXTERNAL_STILL_PENDING_20") else { throw YmuxError.message("Pending check did not inspect/reschedule once without false completion") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("pending-evidence.json"))
        print("PASS natural deadline woke manager once; actual PENDING file read rescheduled next check without asking the user to check")
        try Data("READY_EVIDENCE_20\n".utf8).write(to: status)
        c.acknowledge(manager)
        let secondDue = pending.checks[0].nextCheck
        print("WAIT second natural due time \(ISO8601DateFormatter().string(from: secondDue))")
        try await awaitCondition("ready external condition announced", timeout: 240) {
            c.state.goals?.contains(where: { $0.id == goal.id && $0.checks.isEmpty && $0.completionEvidence.contains("READY_EVIDENCE_20") }) == true && c.state.sessions.first(where: { $0.id == manager })?.activity == "Idle"
        }
        let ready = c.state.goals!.first { $0.id == goal.id }!, session = c.state.sessions.first { $0.id == manager }!
        guard reviews().count == 2, reviews()[1].time >= secondDue,
              ready.status == "active", !ready.humanActions.isEmpty, c.goalGroup(ready) == "Ready for review",
              session.unread, session.latestOutput.contains("EXTERNAL_WAIT_FINISHED_20"),
              c.state.goals!.first(where: { $0.id == other.id })!.revision == other.revision else { throw YmuxError.message("Ready check failed to surface scoped user evidence or changed an unrelated goal") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("ready-evidence.json"))
        print("PASS second natural deadline read changed READY file, cleared wait, exposed Ready for review/human action and unread manager result; unrelated goal unchanged")
        c.stopMaintenance()
        for goal in c.state.goals ?? [] { try c.setGoalStatus(goal.id, status: "done") }
        print("EXTERNAL WAIT PROBE PASS \(root.path)")
    }
}
