import Foundation
import YmuxCore

extension Probe {
    @MainActor static func workerTitleProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-worker-title-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects"), meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA \(root.path)")
        do {
            let manager: String
            manager = try await c.createSession(projectID: meta.path, title: "Current title manager", workspace: meta.path, manager: true, readOnly: true)
            let goal = try c.updateGoal(managerID: manager, args: ["title": "Worker title verification", "human_actions": ["Review isolated fixture"]])
            let worker = try await c.createSession(projectID: meta.path, title: "Old completed task", workspace: meta.path, manager: false, readOnly: true, parentID: manager)
            try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: 0)
            try await c.send(worker, text: "Reply OLD_TASK_DONE only.")
            try await waitFor("OLD_TASK_DONE", sessionID: worker, coordinator: c)
            let original = c.state.sessions.first { $0.id == worker }!
            for archived in [false, true] {
                if archived { try c.retireWorker(worker, expectedRevision: c.state.sessions.first { $0.id == worker }!.revision) }
                let title = archived ? "Check deployment notes" : "Check test coverage"
                let marker = archived ? "ARCHIVED_TITLE_OK" : "ACTIVE_TITLE_OK"
                try await c.send(manager, text: "Private test: reuse your existing \(archived ? "archived" : "idle") worker \(worker) for a new related objective, '\(title)', under existing goal \(goal.id). Have it reply \(marker) only; no files, commands or other work. Keep this same conversation, project, workspace and read-only policy. Dispatch exactly once, then reply TITLE_DISPATCHED without waiting or changing goals. No new workers.")
                try await waitFor("TITLE_DISPATCHED", sessionID: manager, coordinator: c)
                try await waitFor(marker, sessionID: worker, coordinator: c)
                let changed = c.state.sessions.first { $0.id == worker }!
                guard changed.title.lowercased().contains(archived ? "deployment" : "coverage"), changed.threadID == original.threadID, changed.workspace == original.workspace, changed.readOnly == original.readOnly, changed.parentID == manager else { throw YmuxError.message("Title/identity mismatch: \(changed.title)") }
                print("PASS current \(archived ? "archived reuse" : "idle assignment"): \(changed.title)")
            }
        }
        guard c.state.sessions.count == 2 else { throw YmuxError.message("Unexpected new sessions") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("WORKER TITLE PROBE PASS \(root.path)")
    }
}
