import XCTest
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

final class AgentUpdaterTests: XCTestCase {
    private func fixture(_ body: String?, executable: Bool = true) throws -> (URL, [String: String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-agent-update-" + UUID().uuidString)
        let config = root.appendingPathComponent("custom config/ymux")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        if let body {
            let hook = config.appendingPathComponent("update-agents")
            try ("#!/bin/sh\n" + body).write(to: hook, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: hook.path)
        }
        return (root, ["HOME": root.path, "XDG_CONFIG_HOME": root.appendingPathComponent("custom config").path, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"])
    }
    func testExecutableHookUsesXDGPathAndRunnerEnvironmentAndShowsBothStreams() throws {
        let (root, env) = try fixture("echo stdout; echo stderr >&2; echo \"$HOME\" > \"$HOME/ran\"\n")
        var lines: [String] = []
        XCTAssertEqual(AgentUpdater.run(stateDirectory: root, environment: env, output: { lines.append($0) }), 0)
        XCTAssertTrue(lines.contains("stdout")); XCTAssertTrue(lines.contains("stderr"))
        XCTAssertTrue(lines.joined().contains("custom config/ymux/update-agents"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("ran"), encoding: .utf8), root.path + "\n")
    }
    func testHookNonzeroIncludesStatusAndLastOutput() throws {
        let (root, env) = try fixture("echo first; echo last >&2; exit 42\n")
        var lines: [String] = []
        XCTAssertEqual(AgentUpdater.run(stateDirectory: root, environment: env, output: { lines.append($0) }), 1)
        XCTAssertTrue(lines.joined().contains("status 42")); XCTAssertTrue(lines.joined().contains("Last hook output:\nfirst\nlast"))
    }
    func testShortTimeoutKillsGrandchildAndReportsLastOutput() throws {
        // The first script a new test process runs can take over a second to start on macOS.
        let (warmRoot, warmEnv) = try fixture("exit 0\n")
        XCTAssertEqual(AgentUpdater.run(stateDirectory: warmRoot, environment: warmEnv, output: { _ in }), 0)
        let (root, env) = try fixture("echo before-timeout; sleep 60 &\necho $! > \"$HOME/child\"\nwait\n")
        var lines: [String] = []; let before = Date()
        XCTAssertEqual(AgentUpdater.run(stateDirectory: root, environment: env, timeout: 1, output: { lines.append($0) }), 124)
        XCTAssertLessThan(Date().timeIntervalSince(before), 5)
        XCTAssertTrue(lines.joined().contains("timed out")); XCTAssertTrue(lines.joined().contains("before-timeout"))
        let child = try XCTUnwrap(Int32(try String(contentsOf: root.appendingPathComponent("child"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        // A killed orphan may remain a zombie briefly; it must not execute again.
        usleep(50_000)
        #if os(macOS)
        XCTAssertEqual(kill(child, 0), -1)
        #endif
    }
    @MainActor func testMissingAndNonExecutableHookReportsSavedCLIPathsAndVersions() throws {
        for executable in [false, true] {
            let (root, env) = try fixture(executable ? nil : "exit 99\n", executable: false)
            let c = try Coordinator(directory: root.appendingPathComponent("state"))
            let cli = root.appendingPathComponent("chosen-cli")
            try "#!/bin/sh\necho fixture-version-346\n".write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
            c.state.settings.executable = cli.path; c.state.settings.claudeExecutable = cli.path; c.state.settings.piExecutable = cli.path
            try c.persist()
            var lines: [String] = []
            XCTAssertEqual(AgentUpdater.run(stateDirectory: c.directory, environment: env, output: { lines.append($0) }), 3)
            XCTAssertTrue(lines[0].contains("agent CLIs did not change"))
            XCTAssertEqual(lines.filter { $0 == "fixture-version-346" }.count, 3)
            XCTAssertTrue(lines.contains("Codex: \(cli.path) --version")); XCTAssertTrue(lines.contains("Claude Code: \(cli.path) --version")); XCTAssertTrue(lines.contains("Pi: \(cli.path) --version"))
        }
    }
    func testEmptyXDGUsesHomeConfig() throws {
        let (root, _) = try fixture(nil)
        let folder = root.appendingPathComponent(".config/ymux")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hook = folder.appendingPathComponent("update-agents")
        try "#!/bin/sh\necho fallback\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        var lines: [String] = []
        XCTAssertEqual(AgentUpdater.run(stateDirectory: root, environment: ["HOME": root.path, "XDG_CONFIG_HOME": ""], output: { lines.append($0) }), 0)
        XCTAssertTrue(lines.contains("fallback"))
    }
}
