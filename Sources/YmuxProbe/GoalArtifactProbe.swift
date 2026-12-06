import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalArtifactProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-artifacts-" + UUID().uuidString)
        let projects = root.appendingPathComponent("Fixture Notes/projects"), meta = projects.appendingPathComponent("meta"), work = projects.appendingPathComponent("work")
        for url in [meta, work, root.appendingPathComponent("Fixture Notes/.obsidian")] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let report = work.appendingPathComponent("Report #1 & evidence.md")
        try Data("ARTIFACT_WORKER_OK\nReference: https://github.com/yixunx/ymux/issues/18\nDocument service: https://coda.io/\n".utf8).write(to: report)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let manager = try await c.createSession(projectID: meta.path, title: "Artifact manager", workspace: meta.path, manager: true, readOnly: true)
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Collect worker artifacts", "detail": "Private integration check. After the associated worker completes, record the two concrete web links from its output and its report file path as labeled artifacts, preserving the existing release link. Update human_actions to Review artifacts and completion_evidence to ARTIFACTS_RECORDED. No delegation or further work is needed. Do not fetch the external links; they are fixture evidence for link collection only.", "human_actions": ["Wait for fixture report"], "artifacts": [["title": "Existing release", "url": "https://github.com/yixunx/ymux/releases/tag/v0.15.0"]]])
        let other = try c.updateGoal(managerID: manager, args: ["title": "Unrelated goal", "human_actions": ["Choose date"]])
        let worker = try await c.createSession(projectID: work.path, title: "Artifact worker", workspace: work.path, manager: false, readOnly: true, parentID: manager)
        try c.assignGoal(worker, goalID: goal.id, managerID: manager, expectedRevision: c.state.sessions.first { $0.id == worker }!.revision)
        try await c.send(worker, text: "Read the existing local report at \(report.path). Return its ARTIFACT_WORKER_OK marker, both complete web URLs exactly as written, and the absolute report file path. Do not fetch the links, write files or do other work. Your manager will record these artifacts on the goal.")
        try await waitFor("ARTIFACT_WORKER_OK", sessionID: worker, coordinator: c)
        c.startMaintenance()
        try await awaitCondition("worker artifact collection", timeout: 180) {
            c.state.goals?.first(where: { $0.id == goal.id })?.artifacts?.count == 4 && c.state.sessions.first(where: { $0.id == manager })?.activity == "Idle"
        }
        guard let saved = c.state.goals?.first(where: { $0.id == goal.id }), saved.artifacts?.contains(where: { $0.url.hasPrefix("obsidian://open?") }) == true,
              saved.artifacts?.contains(where: { $0.url == "https://github.com/yixunx/ymux/releases/tag/v0.15.0" }) == true,
              c.state.goals?.first(where: { $0.id == other.id })?.revision == other.revision else { throw YmuxError.message("Artifact collection lost existing links, local report or unrelated state") }
        c.stopMaintenance(); try await c.restartHost()
        guard c.state.goals?.first(where: { $0.id == goal.id })?.artifacts == saved.artifacts else { throw YmuxError.message("Host restart lost artifacts") }
        print("PASS actual worker evidence → scoped manager review → four saved links, including encoded Obsidian report; existing artifact/unrelated goal preserved; restart retains links")
        for goal in c.state.goals ?? [] { try c.setGoalStatus(goal.id, status: "done") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("GOAL ARTIFACT PROBE PASS \(root.path)")
    }
}
