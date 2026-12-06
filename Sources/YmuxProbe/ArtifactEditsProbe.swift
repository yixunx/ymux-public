import Foundation
import YmuxCore

extension Probe {
    /// #170: a lead whose goal already has more than 20 artifacts adds one and
    /// removes another when the user asks, and every other entry survives.
    @MainActor static func artifactEditsProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-artifact-edits-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("DATA " + root.path)
        await c.refreshModelCatalog()
        let choice = try cheapCodexChoice(c.availableModelChoices, preferred: nil)
        print("MODEL \(choice.model) \(choice.effort)")
        let front = try await c.createSession(projectID: project.path, title: "Goal manager", workspace: project.path, manager: true, readOnly: true, modelChoice: choice)
        let goal = try c.createGoal(title: "Track CI runs", detail: "Keep this goal's artifacts current when the user asks. Keep the goal open, with work_state=human and human_actions=[Ask for another change] after answering in its discussion.", projectIDs: [project.path], workState: .human, humanAction: "Ask for another change", modelChoice: choice)
        for _ in 0..<5 { await Task.yield() }
        let owner = try await c.createSession(projectID: project.path, title: "Goal · Track CI runs", workspace: project.path, manager: true, readOnly: true, parentID: front, coordinatorGoalID: goal.id, coordinatorGeneration: 1, modelChoice: choice)
        c.state.goals?[0].managerID = owner; c.state.goals?[0].coordinatorGeneration = 1
        let seeded = try GoalArtifact.parse((0..<22).map { ["title": "CI run \($0)", "url": "https://ci.example.com/runs/\($0)", "description": "Fixture run \($0)"] })
        c.state.goals?[0].artifacts = seeded
        try c.persist("probe.artifact_edits_seed")
        let originalRequest = c.client.onRequest
        var calls: [Object] = []
        c.client.onRequest = { id, method, params in
            if method == "item/tool/call" { calls.append(["tool": string(params["tool"]), "arguments": object(params["arguments"])]) }
            await originalRequest?(id, method, params)
        }
        try c.postGoalLedgerReply(goal.id, text: "Please add the pull request https://github.com/example/repo/pull/7 as an artifact titled \"Fix PR\", and remove the artifact for CI run 3 (https://ci.example.com/runs/3), which was a mistake. Then reply in the discussion with ARTIFACT_EDIT_OK.")
        c.startMaintenance()
        try await awaitCondition("lead edits artifacts", timeout: 300) {
            c.goalLedger(goal.id).contains { $0.authorID == owner && $0.body.contains("ARTIFACT_EDIT_OK") } && c.state.sessions.allSatisfy { $0.activeTurn == nil }
        }
        let saved = c.state.goals!.first { $0.id == goal.id }!.artifacts ?? []
        let updates = calls.filter { string($0["tool"]) == "ymux_update_goal" }.map { object($0["arguments"]) }
        let forms = updates.map { args in ["artifacts", "add_artifacts", "remove_artifacts"].filter { args[$0] != nil } }
        let result: Object = ["model": choice.model, "tools": calls.map { string($0["tool"]) }, "artifact_forms": forms, "artifacts": saved.map(\.info)]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("result.json"))
        print("tools=\(calls.map { string($0["tool"]) }) artifact_forms=\(forms)")
        let kept = seeded.filter { $0.url != "https://ci.example.com/runs/3" }
        guard saved.count == 22, saved.contains(where: { $0.url == "https://github.com/example/repo/pull/7" && $0.title == "Fix PR" }),
              kept.allSatisfy({ old in saved.contains { $0.url == old.url && $0.detail == old.detail } }),
              !saved.contains(where: { $0.url == "https://ci.example.com/runs/3" }) else {
            throw YmuxError.message("Artifact edits probe failed; see " + root.appendingPathComponent("result.json").path)
        }
        print("ARTIFACT EDITS PROBE PASS " + root.path)
    }
}
