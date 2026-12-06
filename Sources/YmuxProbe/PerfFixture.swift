import Foundation
import YmuxCore

extension Probe {
    /// Offline stress workspace for the UI performance probe (#121): one large goal
    /// with a long discussion and many workers, plus padding goals and sessions.
    /// `--entries N` (default 10000), `--agents N` (50), `--goals N` (100).
    /// `--switch-goals N` (0) adds N goals for the goal-switch probe (#268), each with
    /// `--switch-entries N` (800) long Markdown posts (tables, code, an image), artifacts,
    /// a review guide, actions and workers; their image folders are printed as `ASSETS`.
    @MainActor static func perfFixture() throws {
        if let i = CommandLine.arguments.firstIndex(of: "--load"), CommandLine.arguments.indices.contains(i + 1) {
            let c = try Coordinator(directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            print("PASS loaded \(c.state.goals?.count ?? 0) goals, \(c.state.sessions.count) sessions"); return
        }
        func option(_ name: String, _ fallback: Int) -> Int {
            let args = CommandLine.arguments
            return args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil } ?? fallback
        }
        let entryCount = option("--entries", 10000), agentCount = option("--agents", 50), goalCount = option("--goals", 100)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-perf-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Perf project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("offline-fixture-no-codex").path
        c.discoverProjects()
        let goal = try PerfFixture.populate(c, project: project, entries: entryCount, agents: agentCount, goals: goalCount)
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: "REPLY_DRAFT_MUST_SURVIVE"))
        for folder in try PerfFixture.addSwitchGoals(c, project: project, count: option("--switch-goals", 0), entries: option("--switch-entries", 800)) { print("ASSETS " + folder.path) }
        WorkspaceUIState(model: c).selectGoal(goal.id)
        try c.persist("probe.perf_fixture")
        c.flushSaves()
        print("NATIVE_DATA " + c.directory.path)
        print("GOAL " + goal.id)
        print("PASS perf fixture: \(entryCount) entries, \(agentCount) agents, \(goalCount + 1) goals, \(c.state.sessions.count) sessions, \((try JSONEncoder().encode(c.state)).count) bytes")
    }
}
