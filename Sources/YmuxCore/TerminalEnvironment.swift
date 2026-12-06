import Foundation

/// The environment embedded terminals start with (#209). Agents used to start
/// through an interactive login shell per terminal, and its startup files could
/// leave a background job behind on every launch. ymux now reads the login
/// environment once, in a shell it cleans up after, and hands it to each
/// terminal in memory; it is never written to the terminal's command file.
extension Coordinator {
    /// Variables that describe the loading shell or another terminal, not the user's setup.
    nonisolated static let shellOnlyVariables: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_", "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
        "TERM_SESSION_ID", "TERMINFO", "ITERM_SESSION_ID", "ITERM_PROFILE", "LC_TERMINAL", "LC_TERMINAL_VERSION", "TMUX", "TMUX_PANE", "STY", "WINDOWID"]
    nonisolated static func terminalVariables(from login: [String: String]) -> [String: String] {
        login.filter { !shellOnlyVariables.contains($0.key) && !inheritedClaudeSessionVariables.contains($0.key) }
    }
    /// Loads it once per connection; concurrent callers share one load.
    @discardableResult public func loadTerminalEnvironment() async -> [String: String] {
        if let terminalEnvironment { return terminalEnvironment }
        if let terminalEnvironmentLoad, let shared = try? await terminalEnvironmentLoad.value { return shared }
        let load = Task.detached(priority: .userInitiated) { Self.terminalVariables(from: try ShellEnvironment.load()) }
        terminalEnvironmentLoad = load
        defer { terminalEnvironmentLoad = nil }
        do {
            let environment = try await load.value
            terminalEnvironment = environment
            return environment
        } catch {
            // Terminals still start, with the app's own environment and the usual
            // executable folders; the next terminal tries loading again.
            errorMessage = "Shell environment for terminals: " + error.localizedDescription
            var fallback = Self.terminalVariables(from: ProcessInfo.processInfo.environment)
            fallback["PATH"] = CodexHost.executableSearchPath(executable: "/usr/bin/env", inheritedPath: fallback["PATH"])
            return fallback
        }
    }
}
