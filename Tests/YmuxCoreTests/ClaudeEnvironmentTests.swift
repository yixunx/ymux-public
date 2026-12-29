import XCTest
@testable import YmuxCore

final class ClaudeEnvironmentTests: XCTestCase {
    /// The terminal gets `.zprofile` and `.zshrc` exports from the environment ymux
    /// loads once and hands it in memory; it doesn't run startup files itself (#209).
    @MainActor func testTerminalGetsLoginAndInteractiveExportsWithoutPersistingThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Claude env ' fixture " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "export YMUX_TEST_LOGIN=login-loaded\n".write(to: root.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        let token = "dummy-token=value\nsecond line"
        let ran = root.appendingPathComponent("zshrc-ran")
        try ("export ANTHROPIC_AUTH_TOKEN=" + CodexHost.quote(token) + "\nexport ANTHROPIC_BASE_URL=https://example.invalid\ntouch " + CodexHost.quote(ran.path) + "\n").write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let environment = Coordinator.terminalVariables(from: try ShellEnvironment.load(shell: "/bin/zsh", base: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path]))
        try FileManager.default.removeItem(at: ran)
        let executable = root.appendingPathComponent("fake claude")
        try "#!/bin/sh\nprintf '%s\\n' \"$YMUX_TEST_LOGIN\" \"$ANTHROPIC_AUTH_TOKEN\" \"$ANTHROPIC_BASE_URL\" \"$PWD\"\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.claudeExecutable = executable.path
        var session = Session(projectID: root.path, title: "Environment fixture", workspace: root.path)
        session.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        session.threadID = "fixture-thread"
        c.claudePlugins[session.id] = root.appendingPathComponent("plugin")
        for resumed in [false, true] {
            session.reportedTurnID = resumed ? "completed-turn" : nil
            let command = try c.claudeTerminalCommand(session)
            let script = try String(contentsOf: c.directory.appendingPathComponent("embedded-\(session.id).command"))
            XCTAssertFalse(script.contains(token))
            XCTAssertFalse(command.contains(token))
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            // What Ghostty starts the terminal with: the loaded environment, in memory.
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            guard !process.isRunning else { process.terminate(); XCTFail("Fixture shell timed out"); return }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(text, "login-loaded\n" + token + "\nhttps://example.invalid\n" + root.resolvingSymlinksInPath().path + "\n")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path), "the terminal ran startup files")
        }
    }
    /// A ymux launched from inside Claude Code must not hand that session's identity to its leads.
    @MainActor func testTerminalDropsInheritedClaudeSessionVariablesButKeepsConfiguration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Claude inherited env " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-claude")
        try """
        #!/bin/sh
        test -z "$YMUX_AGY_CONNECTION$YMUX_AGY_HELPER$YMUX_AGY_SETTINGS$YMUX_AGY_TUI_PID" || exit 1
        printf '[%s][%s][%s][%s]\\n' "$CLAUDECODE" "$CLAUDE_CODE_SESSION_ID" "$CLAUDE_CODE_MESSAGING_SOCKET" "$CLAUDE_CODE_USE_BEDROCK"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.claudeExecutable = executable.path
        var session = Session(projectID: root.path, title: "Inherited env fixture", workspace: root.path)
        session.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        session.threadID = "fixture-thread"
        c.claudePlugins[session.id] = root.appendingPathComponent("plugin")
        let command = try c.claudeTerminalCommand(session)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        let login = ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path, "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "parent-session",
                     "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/parent.sock", "CLAUDE_CODE_USE_BEDROCK": "1",
                     "YMUX_AGY_CONNECTION": "inherited", "YMUX_AGY_HELPER": "helper", "YMUX_AGY_SETTINGS": "settings", "YMUX_AGY_TUI_PID": "1"]
        XCTAssertEqual(Coordinator.terminalVariables(from: login), ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path, "CLAUDE_CODE_USE_BEDROCK": "1"])
        process.environment = login
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        guard !process.isRunning else { process.terminate(); XCTFail("Fixture shell timed out"); return }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(text, "[][][][1]\n")
    }
}
