import Foundation
import YmuxCore

extension Probe {
    @MainActor static func supervisionProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-supervision-\(UUID().uuidString)")
        let projects = root.appendingPathComponent("projects")
        for name in ["meta", "alpha", "beta"] { try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let ui = WorkspaceUIState(model: c)  // the selection a window would have
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let meta = projects.appendingPathComponent("meta").path
        let alpha = projects.appendingPathComponent("alpha").path
        let manager = try await c.createSession(projectID: meta, title: "Supervision manager", workspace: meta, manager: true, readOnly: true)
        c.startMaintenance()
        ui.selectedID = manager
        try await c.send(manager, text: "Use ymux_start_manager to create Alpha lead in project/workspace \(alpha), with this instruction: Start Evidence worker using ymux_start_worker in project/workspace \(alpha), instruction 'Reply WORKER_EVIDENCE_9 only, no tools.' Then end your turn. When the worker's result arrives, acknowledge its message ID with ymux_read_inbox, then reply LEAD_REVIEWED_WORKER_EVIDENCE_9 and finish. You, top manager, reply TOP_STARTED_9 and finish once you've started the lead. Do not start additional work.")
        try await waitFor("TOP_STARTED_9", sessionID: manager, coordinator: c)
        guard let lead = c.state.sessions.first(where: { $0.manager && $0.parentID == manager }) else { throw YmuxError.message("Hierarchy failed") }
        try await waitFor("LEAD_REVIEWED_WORKER_EVIDENCE_9", sessionID: lead.id, coordinator: c)
        guard let worker = c.state.sessions.first(where: { !$0.manager && $0.parentID == lead.id }), ui.selectedID == manager else { throw YmuxError.message("Hierarchy/focus failed") }
        // The front conversation isn't started for mail; it reads the lead's report when next addressed.
        try await c.send(manager, text: "Read your inbox, acknowledge the lead's message, then reply TOP_REVIEWED_WORKER_EVIDENCE_9 and finish.")
        try await waitFor("TOP_REVIEWED_WORKER_EVIDENCE_9", sessionID: manager, coordinator: c)
        guard !c.state.receipts.contains(where: { $0.detail.contains("automatic progress review") }) else { throw YmuxError.message("Unexpected automatic turn") }
        print("PASS nested worker → middle → top reports, acknowledgements, no progress-review turns; selection preserved")
        try await c.send(manager, text: "Run the shell command sleep 20 once, then wait for my next instruction; do not create any sessions.")
        try await awaitCondition("manager running") { c.state.sessions.first(where: { $0.id == manager })?.activeTurn != nil }
        try await Task.sleep(nanoseconds: 5_000_000_000)
        try await c.steer(manager, text: "Reply HUMAN_STEER_9 now and end your turn. Do not call any more tools.")
        try await waitFor("HUMAN_STEER_9", sessionID: manager, coordinator: c)
        print("PASS human steering reaches a running turn")
        let message = try c.sendMessage(from: worker.id, to: manager, text: "IDLE_MAIL_9")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        guard c.state.sessions.first(where: { $0.id == manager })?.activeTurn == nil else { throw YmuxError.message("Inbox unexpectedly started an idle turn") }
        let thread = c.state.sessions.first(where: { $0.id == manager })!.threadID
        c.client.disconnect()
        try await awaitCondition("automatic reconnect", timeout: 45) { c.client.connected && c.connection == "Connected" && !c.busy }
        guard c.state.sessions.first(where: { $0.id == manager })?.threadID == thread, jsonText(c.inboxResult(manager)).contains(string(message["message_id"])) else { throw YmuxError.message("Reconnect lost inbox or conversation") }
        try await c.send(manager, text: "Read your inbox and acknowledge IDLE_MAIL_9, then inspect worker \(worker.id) and retire it with ymux_archive_worker. Reply RETIRED_9. Do no other work.")
        try await waitFor("RETIRED_9", sessionID: manager, coordinator: c)
        guard c.state.sessions.first(where: { $0.id == worker.id })?.archived == true else { throw YmuxError.message("Worker retirement failed") }
        print("PASS idle inbox never wakes manager; reconnect retains message and thread; retirement works")

        for session in c.state.sessions where session.activeTurn != nil { try? await c.interrupt(session.id) }
        try c.persist("probe.completed")
        print("SUPERVISION PROBE PASS \(root.path)")
    }
    @MainActor static func awaitCondition(_ description: String, timeout: Int = 90, predicate: () -> Bool) async throws {
        for _ in 0..<(timeout * 5) {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw YmuxError.message("Timed out: \(description)")
    }
}
