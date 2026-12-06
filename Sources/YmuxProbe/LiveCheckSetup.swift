import Foundation
import YmuxCore

extension Probe {
    /// Points a fresh data directory at a throwaway project root before launching
    /// the app for a live interface check.
    @MainActor static func liveCheckSetup() throws {
        guard let flag = CommandLine.arguments.firstIndex(of: "--live-check-setup"), CommandLine.arguments.indices.contains(flag + 2) else {
            throw YmuxError.message("Pass --live-check-setup <data directory> <project root>")
        }
        let c = try Coordinator(directory: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
        c.state.settings.projectRoot = CommandLine.arguments[flag + 2]
        // A replacement Claude executable lets a live check exercise launch failures.
        if let claude = ProcessInfo.processInfo.environment["YMUX_LIVE_CLAUDE"] { c.state.settings.claudeExecutable = claude }
        c.discoverProjects()
        // YMUX_LIVE_CLAUDE_SESSIONS=<n> adds that many unstarted Claude Haiku sessions, for restore timing.
        for n in 0..<(ProcessInfo.processInfo.environment["YMUX_LIVE_CLAUDE_SESSIONS"].flatMap(Int.init) ?? 0) {
            guard let project = c.projects.first else { break }
            var s = Session(projectID: project.id, title: "Restore \(n + 1)", workspace: project.path)
            s.modelChoice = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "low")
            s.threadID = UUID().uuidString.lowercased(); s.activity = "Unknown"
            c.state.sessions.append(s)
        }
        try c.persist("probe.live_check_setup")
        print("LIVE_CHECK_SETUP projects=\(c.projects.map(\.name)) sessions=\(c.state.sessions.count)")
    }
}
