import Foundation

/// Where sessions' terminal processes run (docs/architecture.md, "Terminal ownership").
///
/// A terminal-hosted agent's process *is* its terminal: Claude Code, Pi and Antigravity
/// run interactively and talk to ymux over loopback HTTP. So the host, not the UI, decides when that process
/// starts and stops, through this interface. The Mac app's backend is `TerminalPool`
/// (each process inside a Ghostty surface, as before); a headless host uses
/// `PTYTerminalBackend`. A Codex terminal is only an optional TUI client of the Codex
/// host; the Mac UI attaches those itself, through the same backend, so the core
/// sees every running terminal the same way.
///
/// A backend reports what happens to its processes to the coordinator:
/// `terminalStarted` once a process runs, and `terminalEnded` when it ends, with its
/// exit status and last output when it ended by itself.
@MainActor public protocol TerminalBackend: AnyObject {
    /// Starts the session's process unless one is running. `plan` is called only when a
    /// process really starts: building a Claude plan can replace the session's
    /// conversation ID, which must not happen while its process runs.
    func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws
    /// Whether the session's process is running or starting.
    func isRunning(_ id: String) -> Bool
    /// Ends the session's process. Reports `terminalEnded(id, exit: nil)` before
    /// returning (finished-goal parking relies on it), and nothing when the process
    /// then actually exits. The process can still be running for a moment after this
    /// returns; `Coordinator.terminalCLILaunchPlan` waits for it before another start.
    func stop(_ id: String)
    /// Like `stop`, for an agent that's idle and will be resumed (#390): only hangs up its
    /// terminal (SIGHUP), so it can save its conversation and end by itself, however long
    /// that takes. It's never killed.
    func hangUp(_ id: String)
    /// Ends every process, as `stop` does; used before Codex restarts.
    func stopAll()
    /// What the session's terminal shows now, as text; nil when that isn't known (#405).
    func screenText(_ id: String) -> String?
    func activeScreenText(_ id: String) -> String?
}
public extension TerminalBackend {
    func hangUp(_ id: String) { stop(id) }
    func screenText(_ id: String) -> String? { nil }
    func activeScreenText(_ id: String) -> String? { nil }
}

/// How an agent's process starts: the command, its folder and its environment.
public struct LaunchPlan: Equatable, Sendable {
    /// The executable's path, then its arguments.
    public var arguments: [String]
    public var workingDirectory: String
    /// The login environment it starts from (`Coordinator.loadTerminalEnvironment`).
    public var environment: [String: String]
    /// Variables removed from it, then variables set, in order.
    public var unsetting: [String]
    public var setting: [(name: String, value: String)]
    public var columns: Int
    public var rows: Int
    /// Where the process is recorded once it runs, up to its PID (`AgentProcess`, #390).
    public var processRecord: String?

    public init(arguments: [String], workingDirectory: String, environment: [String: String], unsetting: [String] = [],
                setting: [(name: String, value: String)] = [], columns: Int = 120, rows: Int = 40, processRecord: String? = nil) {
        self.arguments = arguments; self.workingDirectory = workingDirectory; self.environment = environment
        self.unsetting = unsetting; self.setting = setting; self.columns = columns; self.rows = rows; self.processRecord = processRecord
    }
    public static func == (a: LaunchPlan, b: LaunchPlan) -> Bool {
        a.arguments == b.arguments && a.workingDirectory == b.workingDirectory && a.environment == b.environment && a.unsetting == b.unsetting
            && a.setting.map(\.name) == b.setting.map(\.name) && a.setting.map(\.value) == b.setting.map(\.value) && a.columns == b.columns && a.rows == b.rows && a.processRecord == b.processRecord
    }

    /// The environment the process gets.
    public var effectiveEnvironment: [String: String] {
        var result = environment
        for name in unsetting { result[name] = nil }
        for (name, value) in setting { result[name] = value }
        return result
    }

    // Record the owner before agy can spawn any helpers. Both shells exec the
    // TUI in place, so the process record and this PID refer to the same launch.
    private var agyOwnerExport: String? {
        guard environment["YMUX_AGY_CONNECTION"] != nil, !unsetting.contains("YMUX_AGY_CONNECTION") else { return nil }
        return "export YMUX_AGY_TUI_PID=$$"
    }

    /// A headless PTY normally spawns the executable directly.
    var spawnArguments: [String] {
        guard let agyOwnerExport else { return arguments }
        return ["/bin/sh", "-c", agyOwnerExport + #"; exec "$@""#, "sh"] + arguments
    }

    /// The plan as a `zsh -f` script, for a terminal that starts a command line (Ghostty).
    /// The environment isn't in it: it goes to the terminal in memory (#209).
    public var shellScript: String {
        let cd = "cd " + CodexHost.quote(workingDirectory)
        let unset = "unset " + unsetting.joined(separator: " ")
        let export = "export " + setting.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        // `exec` keeps the PID, so the record is the agent's own.
        let record = processRecord.map { "{ : > \(CodexHost.quote($0))$$ } 2>/dev/null" }
        var quoted = arguments.map(CodexHost.quote)
        // agy's per-process workspace trust and statusLine must stay in memory.
        if let settings = environment["YMUX_AGY_SETTINGS"], arguments.last == settings, arguments.dropLast().last == "--settings" {
            quoted[quoted.count - 1] = #""${YMUX_AGY_SETTINGS:?}""#
        }
        let exec = "exec " + quoted.joined(separator: " ")
        return ["#!/bin/zsh -f", cd, unset, export, record, agyOwnerExport, exec].compactMap { $0 }.joined(separator: "\n") + "\n"
    }
}

/// How a terminal process ended by itself.
public struct TerminalExit: Equatable, Sendable {
    /// The exit status, or 128 + the signal; nil when unknown.
    public var status: UInt32?
    /// Its last output as text, for explaining a failed start.
    public var output: String
    public init(status: UInt32?, output: String) { self.status = status; self.output = output }
}

extension Coordinator {
    /// Whether this Claude session's process has connected to ymux through its plugin.
    public func claudeIsConnected(_ id: String) -> Bool { claudeReady.contains(id) }

    /// A backend's process for this session is running.
    public func terminalStarted(_ id: String) { embeddedAttachments.insert(id); terminalStartedAt[id] = Date() }

    /// A backend's process for this session ended: by itself (`exit` holds its status and
    /// last output) or because ymux stopped it (`exit` is nil).
    public func terminalEnded(_ id: String, exit: TerminalExit?) {
        let claude = state.sessions.first(where: { $0.id == id })?.provider.terminalHosted == true
        if let exit {
            embeddedAttachments.remove(id)
            if claude { claudeTerminalExited(id, exited: (exit.status, exit.output)) }
        } else {
            if claude { claudeTerminalExited(id) }
            embeddedAttachments.remove(id)
        }
    }

    /// How to start this terminal CLI's process: its extension, conversation, model and
    /// the login environment, without another session's identity.
    public func terminalCLILaunchPlan(_ id: String) async throws -> LaunchPlan {
        try await prepareTerminal(id)
        // Every start of a terminal CLI comes through here, so this is where it waits for an
        // earlier process of the same conversation, whichever path stopped it (#390).
        try await waitForEarlierAgentProcesses(id)
        // Its earlier process has ended, so the history's last mode is the one it ended in, if it ended on SIGHUP.
        let history = await claudeModeHistory(id)
        let environment = await loadTerminalEnvironment()
        guard let session = state.sessions.first(where: { $0.id == id }) else { throw YmuxError.message("Choose an active Claude session") }
        if session.provider == .claude, claudeConversationPersisted(session),
           FileManager.default.fileExists(atPath: claudeProjectsDirectory.path),
           claudeNativeTranscript(session.threadID) == nil {
            let message = session.isHibernated ? claudeConversationGoneMessage(session) : noteClaudeConversationLost(id)
            throw CannotWake(message: message)
        }
        trustManagedFolder(session)
        let arguments = try terminalCLIArguments(session, history: history?.thread == session.threadID ? history?.reading : nil, environment: environment)
        return LaunchPlan(arguments: arguments, workingDirectory: session.workspace, environment: environment,
                          unsetting: Self.inheritedSessionVariables,
                          setting: [("TERM", "xterm-256color"), ("COLORTERM", "truecolor")],
                          processRecord: prepareAgentProcessRecord(session))
    }

    /// Writes the plan's script to `embedded-<id>.command` (owner-only) and returns the
    /// command line that runs it. No startup files: an interactive shell that `exec`s the
    /// agent leaves the jobs its startup files start running forever (#209).
    public func shellCommand(for plan: LaunchPlan, sessionID: String) throws -> String {
        let path = directory.appendingPathComponent("embedded-\(sessionID).command")
        try plan.shellScript.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return "/bin/zsh -f " + CodexHost.quote(path.path)
    }
}

extension Coordinator {
    /// The last permission mode in a Claude session's history, read off the main actor.
    func claudeModeHistory(_ id: String) async -> (thread: String, reading: ClaudeModeHistory.Reading?)? {
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider == .claude, !s.threadID.isEmpty else { return nil }
        let thread = s.threadID, workspace = s.workspace, projects = claudeProjectsDirectory
        let reading = await Task.detached(priority: .userInitiated) { Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects).flatMap { ClaudeModeHistory.last(in: $0, thread: thread) } }.value
        return (thread, reading)
    }
    public func claudeLaunchPlan(_ id: String) async throws -> LaunchPlan { try await terminalCLILaunchPlan(id) }
}
