import Foundation
import YmuxProtocol

enum UsageProbe {
    static func agy(_ executable: String, timeout: TimeInterval = 15) throws -> [UsageParser.Window] {
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw YmuxError.message("agy is not installed.") }
        var environment = ProcessInfo.processInfo.environment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let result: ReviewProcess.Result
        do {
            result = try ReviewProcess.run(executable, ["usage", "--json"], environment: environment,
                                           directory: FileManager.default.temporaryDirectory.path,
                                           timeout: timeout, outputLimit: 1024 * 1024)
        } catch { throw YmuxError.message("Could not start agy usage.") }
        guard !result.timedOut else { throw YmuxError.message("agy usage timed out.") }
        guard result.status == 0, !result.tooLarge else { throw YmuxError.message("agy usage failed. Check agy login and version.") }
        return try UsageParser.agy(result.output)
    }

    /// One private, tool-free TUI. Neither credentials nor the terminal transcript
    /// are read from disk. Don't use PTYProcess.terminate: it escalates to SIGKILL.
    static func claude(_ executable: String, directory: URL, timeout: TimeInterval = 25) async throws -> [UsageParser.Window] {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: executable) else { throw YmuxError.message("Claude Code is not installed.") }
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var env = ProcessInfo.processInfo.environment.filter {
            $0.key != "CLAUDECODE" && $0.key != "CLAUDE_CODE_SESSION_ID" && !$0.key.hasPrefix("CLAUDE_CODE_MESSAGING_")
        }
        env["TERM"] = "xterm-256color"
        env["DISABLE_AUTOUPDATER"] = "1"
        env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        env["CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"] = "1"
        let plan = LaunchPlan(arguments: [executable, "--tools", "", "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
                                          "--setting-sources", "", "--settings", #"{"disableAllHooks":true,"remoteControlAtStartup":false}"#],
                              workingDirectory: directory.path, environment: env, columns: 160, rows: 60)
        let pty: PTYProcess
        do { pty = try PTYProcess(plan) } catch { throw YmuxError.message("Could not start Claude Code.") }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var sent = false, dialog = false
        var windows: [UsageParser.Window] = []
        var problem = "Claude /usage timed out."
        var last = ""
        var stableSince = clock.now
        while !pty.hasExited && clock.now < deadline && !Task.isCancelled {
            let frame = pty.text(characters: 32_000)
            if frame != last {
                last = frame
                stableSince = clock.now
                let normalized = frame.lowercased().filter { !$0.isWhitespace }
                if normalized.contains("notloggedin") || normalized.contains("pleaserun/login") || normalized.contains("signintoclaude") {
                    windows = []
                    problem = "Sign in to Claude Code to see usage."
                    break
                }
                if normalized.contains("failedtoloadusage") || normalized.contains("errorfetchingusage") || normalized.contains("ratelimiterror") {
                    windows = []
                    problem = "Claude Code could not load usage."
                    break
                }
                if sent {
                    windows = UsageParser.claude(frame)
                } else if normalized.contains("quicksafetycheck:") || normalized.contains("itrustthisfolder") || normalized.contains("trustthefilesinthisfolder") {
                    // Never press Enter on a trust prompt or change a project’s trust settings.
                    problem = "Claude Code needs folder trust. Open claude in the host data folder’s usage-probe directory."
                    dialog = true
                    break
                } else if frame.contains("❯") || normalized.contains("?forshortcuts") || frame.hasSuffix("> ") {
                    try? await Task.sleep(for: .milliseconds(150))
                    pty.write(Data("/usage".utf8))
                    try? await Task.sleep(for: .milliseconds(100))
                    pty.write(Data("\r".utf8))
                    sent = true
                }
            }
            // A TUI can draw the session and weekly windows in different frames.
            if !windows.isEmpty && stableSince.duration(to: clock.now) >= .milliseconds(650) { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if pty.hasExited && windows.isEmpty { problem = "Claude Code exited before reporting usage." }
        if !pty.hasExited {
            // Dismiss /usage before typing into the prompt, then allow time to
            // finish writing refreshed login state. Never force-kill the process.
            if sent || dialog {
                pty.write(Data([0x1b]))
                try? await Task.sleep(for: .milliseconds(200))
            }
            if sent {
                pty.write(Data("/exit".utf8))
                try? await Task.sleep(for: .milliseconds(100))
                pty.write(Data("\r".utf8))
            }
            let grace = clock.now.advanced(by: .seconds(3))
            while !pty.hasExited && clock.now < grace { try? await Task.sleep(for: .milliseconds(100)) }
            if !pty.hasExited { pty.hangUp() }
        }
        guard !windows.isEmpty else { throw YmuxError.message(problem) }
        return windows
    }
}
