import Foundation
import YmuxCore

extension Probe {
    /// All conversations and host lifecycle operations belong to this private fixture.
    @MainActor static func standaloneProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-standalone-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        for name in ["0_meta", "Alpha", "Beta"] {
            try FileManager.default.createDirectory(at: projects.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        print("STANDALONE FIXTURE \(root.path)")
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let alpha = projects.appendingPathComponent("Alpha").path
        let id = try await c.createStandaloneSession(projectID: alpha, readOnly: true)
        let blank = c.state.sessions.first { $0.id == id }!
        guard blank.isStandalone, blank.parentID == nil, blank.canAttachTerminal, blank.intent.isEmpty,
              blank.activeTurn == nil, c.state.receipts.isEmpty else { throw YmuxError.message("Creation was not blank/standalone") }
        try await c.prepareTerminal(id)
        _ = try c.embeddedTerminalCommand(id)
        let terminal = RPCClient()
        try await terminal.connect(endpoint: c.terminalEndpoint(id), token: c.host.token)
        let resumed = try await terminal.call("thread/start", [:])
        guard (object(resumed["thread"])["turns"] as? [Object] ?? []).isEmpty else { throw YmuxError.message("Initial thread has unexpected turns") }
        terminal.disconnect()
        print("PASS blank standalone terminal relay attaches before any first instruction; zero model turns")
        let meta = projects.appendingPathComponent("0_meta").path
        let manager = try await c.createSession(projectID: meta, title: "Private adoption check", workspace: meta, manager: true, readOnly: true)
        guard c.state.sessions.first(where: { $0.id == id })?.parentID == nil else { throw YmuxError.message("New manager adopted standalone") }
        try await c.send(id, text: "Private standalone verification. Reply exactly STANDALONE_READY. Do not use tools or perform other work.")
        try await waitFor("STANDALONE_READY", sessionID: id, coordinator: c)
        guard (c.state.supervisorUpdates ?? []).isEmpty, (c.state.goals ?? []).isEmpty,
              c.state.sessions.first(where: { $0.id == manager })?.intent.isEmpty == true else { throw YmuxError.message("Standalone result reached manager") }
        print("PASS first human turn completes without manager assignment, goal, inbox update or manager turn")
        let established = c.state.sessions.first { $0.id == id }!.threadID
        try await c.restartHost()
        guard c.state.sessions.first(where: { $0.id == id })?.threadID == established,
              c.state.sessions.first(where: { $0.id == id })?.parentID == nil,
              c.state.sessions.first(where: { $0.id == id })?.latestOutput.contains("STANDALONE_READY") == true else { throw YmuxError.message("Standalone history changed across private host restart") }
        try await c.send(id, text: "Reply exactly STANDALONE_RESUMED without tools or other work.")
        try await waitFor("STANDALONE_RESUMED", sessionID: id, coordinator: c)
        guard (c.state.supervisorUpdates ?? []).isEmpty else { throw YmuxError.message("Resumed result reached manager") }
        try c.persist("probe.standalone_verified")
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("seed.json"))
        print("PASS same conversation resumes after private host restart; second human turn remains standalone")
        print("THREAD \(established)")
    }
}
