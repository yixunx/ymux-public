#if os(macOS)  // The installer (YmuxMac) runs remote commands from the Mac app.
import XCTest
import YmuxCore
import YmuxMac

/// A host that answers the installer's commands from memory.
private final class FakeHost: @unchecked Sendable {
    var platform = "Linux x86_64"
    var running: String?          // the running server's version
    var installedFile: String?    // `ymuxd version` of ~/.local/bin/ymuxd before the install
    var newVersion = "0.9.0"
    var corruptCopy = false
    var connectDuringCopy = false
    var finalStatus: YmuxdInstaller.CommandOutput?
    var replaced = false
    var agentStatus: Int32 = 3
    var agentOutput = "No executable agent update hook at /home/u/.config/ymux/update-agents; agent CLIs did not change."
    private(set) var lines: [String] = []
    private(set) var inputs: [String: Data] = [:]
    private let lock = NSLock()

    var commands: [String] { lock.withLock { lines } }
    func ran(_ fragment: String) -> Bool { commands.contains { $0.contains(fragment) } }

    func run(_ arguments: [String], _ input: Data?) -> YmuxdInstaller.CommandOutput {
        XCTAssertEqual(Array(arguments.prefix(2)), ["/bin/zsh", "-lc"])
        let line = arguments[2]
        lock.withLock { lines.append(line); if let input { inputs[line] = input } }
        if line.contains("uname -sm") { return .init(status: 0, stdout: platform + "\n") }
        if line.hasSuffix("ymuxd\" status'") {
            if replaced, let finalStatus { return finalStatus }
            guard let running else { return .init(status: 3, stdout: "ymuxd isn't running (data /home/u/.local/share/ymux)\n") }
            return .init(status: 0, stdout: "ymuxd is running (pid 42, data /home/u/.local/share/ymux)\nhost ws, ymux \(running), protocol 1\ngoals: 3, projects: 2\n")
        }
        if line.contains("update-agents") { return .init(status: agentStatus, stdout: agentOutput) }
        if line.contains("] && ") { return installedFile.map { .init(status: 0, stdout: "ymuxd \($0) (1111111)\n") } ?? .init(status: 1, stdout: "") }
        if line.contains("mv -f") { replaced = true }
        if line.contains("cat > ") {
            if connectDuringCopy { running = installedFile }
            let sum = corruptCopy ? String(repeating: "0", count: 64) : YmuxdInstaller.sha256(input ?? Data())
            return .init(status: 0, stdout: "\(sum)  /home/u/.local/bin/ymuxd.new\n")
        }
        if line.hasSuffix("ymuxd.new\" version'") { return .init(status: 0, stdout: "ymuxd \(newVersion) (abc1234)\n") }
        if line.contains(" stop && ") { running = newVersion; return .init(status: 0, stdout: "ymuxd stopped\nymuxd started (pid 43)\n") }
        if line.contains("ensure-running") { running = running ?? newVersion; return .init(status: 0, stdout: "ymuxd started (pid 43)\n") }
        return .init(status: 0, stdout: "")
    }
}

private final class InstallLog: @unchecked Sendable {
    private let lock = NSLock(); private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}

final class YmuxdInstallerTests: XCTestCase {
    private let connect = "coder ssh ws -- ~/.local/bin/ymuxd connect"
    private let binary = Data("a Linux ymuxd".utf8)

    private func installer(_ host: FakeHost, downloads: [String: Data] = [:]) -> YmuxdInstaller {
        YmuxdInstaller(run: { host.run($0, $1) }, download: { url in
            guard let data = downloads[url.lastPathComponent] else { throw URLError(.fileDoesNotExist) }
            return data
        })
    }

    private func localBinary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ymuxd-\(UUID().uuidString)")
        try binary.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRunnerIsTheCommandBeforeYmuxdConnect() {
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: "coder ssh ws -- ~/.local/bin/ymuxd connect"), "coder ssh ws --")
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: "coder ssh ws -- '~/.local/bin/ymuxd' connect"), "coder ssh ws --", "the template's quoted path")
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: RemoteHostConfig.commandTemplate.replacingOccurrences(of: "<workspace>", with: "ws")), "coder ssh ws --")
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: "  ssh box ~/.local/bin/ymuxd connect\n"), "ssh box")
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: "ssh -p 2222 box ymuxd connect"), "ssh -p 2222 box")
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: "coder ssh ws -- .local/bin/ymuxd   connect"), "coder ssh ws --")
        for command in ["ssh box ymuxd serve", "ssh box notymuxd connect", "coder ssh ws -- bash", "ymuxd connect", "~/.local/bin/ymuxd connect", ""] {
            XCTAssertNil(YmuxdInstaller.runner(forConnectCommand: command), command)
        }
    }

    func testReleaseAssetURLs() {
        let urls = YmuxdInstaller.releaseAssetURLs(version: "0.9.0")
        XCTAssertEqual(urls.binary.absoluteString, "https://github.com/yixunx/ymux/releases/download/v0.9.0/ymuxd-linux-x86_64")
        XCTAssertEqual(urls.checksums.absoluteString, "https://github.com/yixunx/ymux/releases/download/v0.9.0/SHA256SUMS")
    }

    func testChecksumsParsing() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "B", count: 64)
        XCTAssertEqual(YmuxdInstaller.checksum(in: "\(a)  ymux-macos-arm64.zip\n\(b)  ymuxd-linux-x86_64\n"), b.lowercased())
        XCTAssertEqual(YmuxdInstaller.checksum(in: "\(a) *ymuxd-linux-x86_64"), a, "binary mode")
        XCTAssertNil(YmuxdInstaller.checksum(in: "\(a)  ymux-macos-arm64.zip\n"))
        XCTAssertNil(YmuxdInstaller.checksum(in: "abc  ymuxd-linux-x86_64\n"), "not a SHA-256")
        XCTAssertNil(YmuxdInstaller.checksum(in: "\(a)  ymuxd-linux-x86_64.sig\n"))
    }

    func testVersionParsing() {
        XCTAssertEqual(YmuxdInstaller.version(fromVersionOutput: "ymuxd 0.9.0 (abc1234+changes)\n"), "0.9.0")
        XCTAssertNil(YmuxdInstaller.version(fromVersionOutput: "sh: ymuxd: not found"))
        XCTAssertEqual(YmuxdInstaller.runningVersion(fromStatus: "ymuxd is running (pid 1, data /d)\nhost ws, ymux 0.8.0, protocol 1\ngoals: 0, projects: 1\n"), "0.8.0")
        XCTAssertNil(YmuxdInstaller.runningVersion(fromStatus: "ymuxd is running (pid 1, data /d)\nthe host didn't answer: timeout\n"))
    }

    func testNotRunningIsInstalledAndStarted() async throws {
        let host = FakeHost()
        let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
        XCTAssertEqual(result, .init(installedVersion: "0.9.0", previousVersion: nil, runningVersion: "0.9.0", wasRunning: false, restarted: false))
        XCTAssertTrue(host.ran(" stop && "))
        XCTAssertTrue(host.ran("mv -f"))
        // The command goes through the runner, single-quoted, and the binary through its stdin.
        let copy = try XCTUnwrap(host.commands.first { $0.contains("cat > ") })
        XCTAssertTrue(copy.hasPrefix("coder ssh ws -- 'mkdir -p \"$HOME/.local/bin\" && cat > \"$HOME/.local/bin/ymuxd.new\""), copy)
        XCTAssertEqual(host.inputs[copy], binary)
        XCTAssertEqual(host.commands.first, "coder ssh ws -- 'uname -sm'")
        XCTAssertTrue(result.startupHook.contains(#"[ -x "$HOME/.local/bin/ymuxd" ] && ("$HOME/.local/bin/ymuxd" ensure-running >/dev/null 2>&1 &)"#))
        XCTAssertTrue(result.summary.contains("Started"))
    }

    func testConnectStartsOldSupervisorDuringCopyWhileInitialStatusWasDown() async throws {
        for version in ["0.8.0", "0.9.0"] {
            let host = FakeHost()
            host.installedFile = version
            host.connectDuringCopy = true
            let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
            XCTAssertFalse(result.wasRunning)
            XCTAssertEqual(result.previousVersion, version)
            XCTAssertTrue(host.ran(" stop && "))
            XCTAssertEqual(result.runningVersion, "0.9.0")
            XCTAssertTrue(result.summary.contains("Started ymuxd 0.9.0"))
            XCTAssertTrue(host.commands.last?.hasSuffix("ymuxd\" status'") == true)
        }
    }

    func testFinalStatusMustConfirmInstalledVersionEvenWhenEnsureAcceptedTheSocket() async throws {
        for (status, text, reported) in [(Int32(3), "supervisor: pid 42", nil as String?),
                                         (0, "the host didn't answer", nil),
                                         (0, "host ws, ymux 0.8.0, protocol 1", "0.8.0")] {
            let host = FakeHost()
            host.finalStatus = .init(status: status, stdout: text)
            do {
                _ = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
                XCTFail("No verified server")
            } catch let error as YmuxdInstaller.InstallError {
                XCTAssertEqual(error, .runningVersion(expected: "0.9.0", reported: reported, status: status))
                XCTAssertFalse(error.localizedDescription.contains("Started"))
                if let reported { XCTAssertTrue(error.localizedDescription.contains(reported)) }
            }
        }
    }

    func testRunningSameVersionIsNotRestarted() async throws {
        let host = FakeHost(); host.running = "0.9.0"
        let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
        XCTAssertEqual(result, .init(installedVersion: "0.9.0", previousVersion: "0.9.0", runningVersion: "0.9.0", wasRunning: true, restarted: false))
        XCTAssertFalse(host.ran("ensure-running")); XCTAssertFalse(host.ran(" stop"))
        XCTAssertTrue(host.ran("mv -f"))
    }

    func testRunningOtherVersionIsRestarted() async throws {
        let host = FakeHost(); host.running = "0.8.0"
        let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: YmuxdInstaller.sha256(binary)))
        XCTAssertEqual(result, .init(installedVersion: "0.9.0", previousVersion: "0.8.0", runningVersion: "0.9.0", wasRunning: true, restarted: true))
        XCTAssertTrue(host.ran(#"'"$HOME/.local/bin/ymuxd" stop && "$HOME/.local/bin/ymuxd" ensure-running'"#), host.commands.joined(separator: "\n"))
        XCTAssertTrue(result.summary.contains("ended its agents' running turns"))
        // Renamed before the restart, so the restart runs the new file.
        XCTAssertLessThan(try XCTUnwrap(host.commands.firstIndex { $0.contains("mv -f") }), try XCTUnwrap(host.commands.firstIndex { $0.contains(" stop && ") }))
    }

    func testExecutableHookRunsAfterRenameBeforeRestartAndLogsOutput() async throws {
        let host = FakeHost(); host.running = "0.8.0"; host.agentStatus = 0; host.agentOutput = "Updated Codex, Claude Code and Pi"
        let log = InstallLog()
        let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil)) { log.append($0) }
        let commands = host.commands
        XCTAssertLessThan(try XCTUnwrap(commands.firstIndex { $0.contains("mv -f") }), try XCTUnwrap(commands.firstIndex { $0.contains("update-agents") }))
        XCTAssertLessThan(try XCTUnwrap(commands.firstIndex { $0.contains("update-agents") }), try XCTUnwrap(commands.firstIndex { $0.contains(" stop && ") }))
        XCTAssertTrue(log.text.contains(host.agentOutput)); XCTAssertEqual(result.agentUpdateStatus, 0)
    }

    func testAbsentHookLogsPathAndVersionsAndStartsYmuxd() async throws {
        let host = FakeHost(); host.agentOutput += "\nCodex: /host/codex --version\ncodex-cli 0.169.0\nClaude Code: /host/claude --version\n2.1.326\nPi: /host/pi --version\n1.5.2"
        let log = InstallLog()
        _ = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil)) { log.append($0) }
        XCTAssertTrue(log.text.contains("/home/u/.config/ymux/update-agents")); XCTAssertTrue(log.text.contains("codex-cli 0.169.0"))
        XCTAssertTrue(log.text.contains("2.1.326")); XCTAssertTrue(log.text.contains("1.5.2")); XCTAssertTrue(host.ran("ensure-running"))
    }

    func testHookFailureAndTimeoutDoNotPreventRestart() async throws {
        for status: Int32 in [1, 124] {
            let host = FakeHost(); host.running = "0.8.0"; host.agentStatus = status; host.agentOutput = "package update failed\nLast hook output: network unavailable"
            let log = InstallLog()
            let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil)) { log.append($0) }
            XCTAssertTrue(result.restarted); XCTAssertTrue(host.ran(" stop && "))
            XCTAssertTrue(result.summary.contains("Agent update failed")); XCTAssertTrue(log.text.contains("continuing ymuxd update"))
            XCTAssertTrue(log.text.contains("network unavailable"))
        }
    }

    func testSameVersionStillRunsHookWithoutRestart() async throws {
        let host = FakeHost(); host.running = "0.9.0"; host.agentStatus = 0
        let result = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
        XCTAssertTrue(host.ran("update-agents")); XCTAssertFalse(host.ran("ensure-running")); XCTAssertFalse(result.restarted)
    }

    func testCopyThatDoesNotMatchIsNotRenamed() async throws {
        let host = FakeHost(); host.corruptCopy = true
        do {
            _ = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
            XCTFail("Installed a corrupt copy")
        } catch YmuxdInstaller.InstallError.checksumMismatch(let file, _, _) { XCTAssertEqual(file, "The copy on the host") }
        XCTAssertFalse(host.ran("mv -f")); XCTAssertFalse(host.ran("ensure-running"))
        XCTAssertTrue(host.ran("rm -f \"$HOME/.local/bin/ymuxd.new\""))
    }

    func testLocalFileWithAnotherChecksumIsRefusedBeforeTheHost() async throws {
        let host = FakeHost()
        do {
            _ = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: String(repeating: "1", count: 64)))
            XCTFail("Installed a file that doesn't match")
        } catch YmuxdInstaller.InstallError.checksumMismatch {}
        XCTAssertEqual(host.commands, [])
    }

    func testWrongPlatformIsRefused() async throws {
        let host = FakeHost(); host.platform = "Linux aarch64"
        do {
            _ = try await installer(host).install(connectCommand: connect, version: "0.9.0", source: .file(try localBinary(), sha256: nil))
            XCTFail("Installed on aarch64")
        } catch let error as YmuxdInstaller.InstallError { XCTAssertEqual(error, .unsupportedPlatform("Linux aarch64")) }
        XCTAssertFalse(host.ran("cat > ")); XCTAssertFalse(host.ran("mv -f"))
    }

    func testNotARemoteHost() async throws {
        do {
            _ = try await installer(FakeHost()).install(connectCommand: "ssh box bash", version: "0.9.0", source: .file(try localBinary(), sha256: nil))
            XCTFail("Accepted a command without ymuxd connect")
        } catch let error as YmuxdInstaller.InstallError { XCTAssertEqual(error, .notARemoteHost("ssh box bash")) }
    }

    func testReleaseIsDownloadedAndChecked() async throws {
        let sums = Data("\(String(repeating: "a", count: 64))  ymux-macos-arm64.zip\n\(YmuxdInstaller.sha256(binary))  ymuxd-linux-x86_64\n".utf8)
        let host = FakeHost(); host.running = "0.8.0"
        let result = try await installer(host, downloads: ["SHA256SUMS": sums, "ymuxd-linux-x86_64": binary]).install(connectCommand: "ssh box ymuxd connect", version: "0.9.0")
        XCTAssertTrue(result.restarted)
        XCTAssertEqual(host.inputs[try XCTUnwrap(host.commands.first { $0.contains("cat > ") })], binary)
        XCTAssertTrue(host.commands.allSatisfy { $0.hasPrefix("ssh box '") })

        // A download that doesn't match SHA256SUMS never reaches the host.
        let tampered = FakeHost()
        do {
            _ = try await installer(tampered, downloads: ["SHA256SUMS": sums, "ymuxd-linux-x86_64": Data("other".utf8)]).install(connectCommand: connect, version: "0.9.0")
            XCTFail("Installed a tampered download")
        } catch YmuxdInstaller.InstallError.checksumMismatch {}
        XCTAssertEqual(tampered.commands, [])

        // A release binary must report the release's version.
        let other = FakeHost(); other.newVersion = "0.8.9"
        do {
            _ = try await installer(other, downloads: ["SHA256SUMS": sums, "ymuxd-linux-x86_64": binary]).install(connectCommand: connect, version: "0.9.0")
            XCTFail("Installed another version")
        } catch let error as YmuxdInstaller.InstallError { XCTAssertEqual(error, .wrongVersion(expected: "0.9.0", reported: "ymuxd 0.8.9 (abc1234)")) }
        XCTAssertFalse(other.ran("mv -f")); XCTAssertTrue(other.ran("rm -f"))
    }

    /// The real process runner and quoting against a "host" that is a temporary HOME on this Mac,
    /// with a shell-script ymuxd and a `uname` that says Linux.
    func testInstallsOnALocalHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymuxd-host-\(UUID().uuidString)").resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin"), home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        func script(_ url: URL, _ text: String) throws {
            try Data(("#!/bin/sh\n" + text).utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try script(bin.appendingPathComponent("uname"), "echo 'Linux x86_64'\n")
        try script(bin.appendingPathComponent("sha256sum"), "exec /usr/bin/shasum -a 256 \"$@\"\n")
        // A ymuxd whose server is a file holding the version it runs; padded so the copy spans many pipe buffers.
        let fake = root.appendingPathComponent("ymuxd")
        try script(fake, """
            state="$HOME/running"
            case "$1" in
            version) echo "ymuxd 0.9.0 (abc1234)" ;;
            status) [ -f "$state" ] || { echo "ymuxd isn't running"; exit 3; }; echo "ymuxd is running (pid 1, data $HOME)"; echo "host local, ymux $(cat "$state"), protocol 1" ;;
            ensure-running) [ -f "$state" ] || echo 0.9.0 > "$state"; echo "ymuxd started (pid 1)" ;;
            update-agents) echo "No executable agent update hook at $HOME/.config/ymux/update-agents; agent CLIs did not change."; exit 3 ;;
            stop) rm -f "$state"; echo "ymuxd stopped" ;;
            esac
            exit 0

            """ + String(repeating: "# padding padding padding padding padding padding padding padding\n", count: 16_000))
        let connect = "env HOME=\(home.path) PATH=\(bin.path):/usr/bin:/bin /bin/sh -c ~/.local/bin/ymuxd connect"
        XCTAssertEqual(YmuxdInstaller.runner(forConnectCommand: connect), "env HOME=\(home.path) PATH=\(bin.path):/usr/bin:/bin /bin/sh -c")

        let installer = YmuxdInstaller()
        let fresh = try await installer.install(connectCommand: connect, version: "0.9.0", source: .file(fake, sha256: nil))
        XCTAssertEqual(fresh, .init(installedVersion: "0.9.0", previousVersion: nil, runningVersion: "0.9.0", wasRunning: false, restarted: false))
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("running"), encoding: .utf8), "0.9.0\n", "started")

        // An older server is running: the update restarts it.
        try "0.8.0\n".write(to: home.appendingPathComponent("running"), atomically: true, encoding: .utf8)
        let first = try await installer.install(connectCommand: connect, version: "0.9.0", source: .file(fake, sha256: nil))
        XCTAssertEqual(first, .init(installedVersion: "0.9.0", previousVersion: "0.8.0", runningVersion: "0.9.0", wasRunning: true, restarted: true))
        let installed = home.appendingPathComponent(".local/bin/ymuxd")
        XCTAssertEqual(try Data(contentsOf: installed), try Data(contentsOf: fake))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.path + ".new"))
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("running"), encoding: .utf8), "0.9.0\n")

        let again = try await installer.install(connectCommand: connect, version: "0.9.0", source: .file(fake, sha256: nil))
        XCTAssertEqual(again, .init(installedVersion: "0.9.0", previousVersion: "0.9.0", runningVersion: "0.9.0", wasRunning: true, restarted: false))
    }
}
#endif
