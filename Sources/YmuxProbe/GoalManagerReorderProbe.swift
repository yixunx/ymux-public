import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalManagerReorderProbe() async throws {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-manager-order-" + UUID().uuidString)
            let project = root.appendingPathComponent("projects/Priority fixture")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let c = try Coordinator(directory: root.appendingPathComponent("data"))
            c.state.settings.projectRoot = project.deletingLastPathComponent().path
            c.discoverProjects(); try await c.connect()
            defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
            var calls: [Object] = []
            let originalRequest = c.client.onRequest
            c.client.onRequest = { id, method, params in
                if method == "item/tool/call" { calls.append(["tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
                await originalRequest?(id, method, params)
            }
            let manager: String
            manager = try await c.createSession(projectID: project.path, title: "Goal manager", workspace: project.path, manager: true, readOnly: true)
            let definitions = [("Later — review next month's plan", "Due in a month."), ("Today — approve tonight's deadline", "Must be approved tonight."), ("Tomorrow — review tomorrow's draft", "Due tomorrow evening.")]
            var ids: [String] = []
            for (title, detail) in definitions {
                let g = try c.createGoal(title: title, detail: detail, projectIDs: [project.path], workState: .human, humanAction: "Review")
                ids.append(g.id)
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            let before = try encoder.encode(c.state.goals), original = c.state.sessions.first { $0.id == manager }!
            calls.removeAll()
            try await c.send(manager, text: "Private fixture: reorder my three goals based on your recommendation of what I should do next, considering their deadlines. Apply the sidebar ordering, then explain your recommendation briefly and end with ORDER_APPLIED_75. Do not create goals/workers, change goal state/actions, run shell commands, or do project work.")
            try await waitFor("ORDER_APPLIED_75", sessionID: manager, coordinator: c)
            let expected = [ids[1],ids[2],ids[0]], after = c.state.sessions.first { $0.id == manager }!
            guard c.prioritizedGoals.map(\.id) == expected,
                  try encoder.encode(c.state.goals) == before,
                  c.state.sessions.count == 1, after.threadID == original.threadID, after.readOnly == original.readOnly else {
                throw YmuxError.message("Goal-manager ordering changed goal/session state or failed to apply the recommendation")
            }
            let reorderCalls = calls.filter { call in
                string(call["tool"]) == "ymux_reorder_goals"
            }
            guard reorderCalls.count == 1 else { throw YmuxError.message("Expected one direct reorder call") }
            try await c.restartHost()
            guard c.prioritizedGoals.map(\.id) == expected, c.state.sessions.first(where: { $0.id == manager })?.threadID == original.threadID else { throw YmuxError.message("Order/conversation changed after restart") }
            let evidence: Object = ["expected": expected, "calls": calls, "output": after.latestOutput, "thread": after.threadID]
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("evidence.json"))
            try c.archive(manager)
            c.state.settings.executable = root.appendingPathComponent("offline-fixture-no-codex").path
            try c.persist("probe.manager_order_verified")
            c.client.disconnect(); try c.host.stopOwned()
            try await awaitCondition("private order host exit", timeout: 15) { !c.host.isRunning }
            print("PASS current direct manager: recommended order applied once; same conversation, unchanged goals, restart retained")
            print("NATIVE_DATA " + c.directory.path)
        }
    }
}
