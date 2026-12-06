import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalDirectTurnProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-direct-turn-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        for name in ["0_meta", "PausedProject"] { try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true) }
        print("DIRECT TURN FIXTURE \(root.path)")
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let meta = projects.appendingPathComponent("0_meta").path, work = projects.appendingPathComponent("PausedProject").path
        let manager = try await c.createSession(projectID: meta, title: "Paused goal manager", workspace: meta, manager: true, readOnly: true)
        let parent = try c.updateGoal(managerID: manager, args: ["title": "Paused parent", "human_actions": ["Keep this fixture paused"]])
        let child = try c.updateGoal(managerID: manager, args: ["title": "Direct conversation fixture", "parent_goal_id": parent.id, "project_ids": [work], "human_actions": ["Review fixture"]])
        let worker = try await c.createSession(projectID: work, title: "Paused goal conversation", workspace: work, manager: false, readOnly: true)
        try await c.send(worker, text: "Private fixture. Reply DIRECT_READY only. Do not use tools or do other work.")
        try await waitFor("DIRECT_READY", sessionID: worker, coordinator: c)
        let saved = c.state.sessions.first { $0.id == worker }!
        try c.assignGoal(worker, goalID: child.id, managerID: manager, expectedRevision: saved.revision)
        try c.setGoalStatus(parent.id, status: "snoozed", until: Date().addingTimeInterval(86400))
        try await c.prepareTerminal(worker)
        let terminal = RPCClient(); try await terminal.connect(endpoint: c.terminalEndpoint(worker), token: c.host.token)
        defer { terminal.disconnect() }
        let params: Object = ["threadId": saved.threadID, "input": [["type": "text", "text": "Reply DIRECT_PAUSED_OK only. Do not use tools or do other work."]]]
        if CommandLine.arguments.contains("--expect-blocked") {
            do { _ = try await terminal.call("turn/start", params); throw YmuxError.message("Expected baseline rejection") }
            catch { guard error.localizedDescription.contains("This goal or an ancestor is paused") else { throw error }; print("REPRODUCED \(error.localizedDescription)") }
        } else {
            _ = try await terminal.call("turn/start", params)
            try await waitFor("DIRECT_PAUSED_OK", sessionID: worker, coordinator: c)
            guard c.state.goals?.first(where: { $0.id == parent.id })?.status == "snoozed",
                  c.state.goals?.first(where: { $0.id == child.id })?.status == "active",
                  c.state.sessions.first(where: { $0.id == manager })?.intent.isEmpty == true else { throw YmuxError.message("Direct input resumed goal automation") }
            do { try await c.send(worker, text: "Must not dispatch", caller: "manager:" + manager); throw YmuxError.message("Expected automated dispatch rejection") }
            catch { guard error.localizedDescription.contains("paused/done") else { throw error } }
            print("PASS direct terminal turn completes under a snoozed ancestor; goal remains paused and manager dispatch stays blocked")
            let binding = c.state.sessions.first { $0.id == worker }!.threadID
            let revision = c.state.sessions.first { $0.id == worker }!.revision
            let receipts = c.state.receipts.count
            do { _ = try await terminal.call("thread/start", ["ephemeral": true]); throw YmuxError.message("Hidden helper unexpectedly started") }
            catch { guard error.localizedDescription.contains("Auxiliary ephemeral") else { throw error } }
            guard c.state.sessions.first(where: { $0.id == worker })?.threadID == binding,
                  c.state.sessions.first(where: { $0.id == worker })?.revision == revision,
                  c.state.receipts.count == receipts else { throw YmuxError.message("Helper changed session state") }
            _ = try await terminal.call("turn/start", ["threadId": binding, "input": [["type": "text", "text": "Reply DIRECT_SECOND_OK only. Do not use tools or do other work."]]])
            try await waitFor("DIRECT_SECOND_OK", sessionID: worker, coordinator: c)
            guard c.state.sessions.first(where: { $0.id == worker })?.threadID == saved.threadID else { throw YmuxError.message("Second message changed conversation") }
            print("PASS hidden ephemeral helper is rejected without state changes; next terminal message succeeds on the original conversation")
        }
        c.state.supervisorUpdates = []
        try c.persist("probe.direct_turn_seed")
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("seed.json"))
        print("SEED \(root.path)")
    }
}
