import Foundation
import CryptoKit
import Darwin
import YmuxCore

/// Installs or updates ymuxd on a remote host from the Mac, as scripts/deploy-ymuxd.sh does
/// from a checkout (docs/ymuxd.md, "Deploy"). A remote host is configured by the shell command
/// that connects to it, such as `coder ssh <workspace> -- '~/.local/bin/ymuxd' connect`; the words
/// before `ymuxd connect` are the runner, which runs any command there.
///
/// The binary is a release's `ymuxd-linux-x86_64`, checked against that release's `SHA256SUMS`,
/// or a local file (`YMUX_YMUXD_BINARY`, for tests and pre-release checks). It always goes to
/// `~/.local/bin/ymuxd` on the host, through `ymuxd.new` and a rename, so a running ymuxd keeps the
/// file it started from. A running ymuxd of another version is restarted, which ends its agents'
/// running turns, as quitting the Mac app does.
public struct YmuxdInstaller: Sendable {
    public static let assetName = "ymuxd-linux-x86_64"
    public static let checksumsName = "SHA256SUMS"
    public static let platform = "Linux x86_64"
    /// The host's `ymuxd`, as its shell spells it.
    public static let remoteBinary = "\"$HOME/.local/bin/ymuxd\""
    static let remoteNew = "\"$HOME/.local/bin/ymuxd.new\""

    /// What to show after an install: the line that starts ymuxd when the host starts, and where it goes.
    /// The same line as scripts/deploy-ymuxd.sh prints (docs/ymuxd.md, "Startup hook").
    public static let startupHook = """
        `ymuxd connect` starts ymuxd whenever this Mac connects, so a startup hook is needed only for agents to carry on after the server restarts while the Mac isn't connected. Add this line to the server's dotfiles install script (Coder runs it at each start) or its template's startup script, or failing those to ~/.profile (which runs only when someone logs in):

            [ -x "$HOME/.local/bin/ymuxd" ] && ("$HOME/.local/bin/ymuxd" ensure-running >/dev/null 2>&1 &)
        """

    public enum Source: Sendable, Equatable {
        /// The GitHub release for the version being installed.
        case release
        /// A local Linux x86_64 binary; with no `sha256`, its own digest is used.
        case file(URL, sha256: String?)
    }

    public struct Result: Sendable, Equatable {
        /// What `ymuxd version` of the new file says.
        public var installedVersion: String
        /// The running ymuxd's version before, else the replaced file's; nil when there was no ymuxd.
        public var previousVersion: String?
        /// The version returned by the live server after installation.
        public var runningVersion: String?
        public var wasRunning: Bool
        /// A running ymuxd of another version was stopped and started: its agents' running turns ended.
        public var restarted: Bool
        public var agentUpdateStatus: Int32 = 3
        public var startupHook: String { YmuxdInstaller.startupHook }

        public init(installedVersion: String, previousVersion: String?, runningVersion: String?, wasRunning: Bool, restarted: Bool) {
            self.installedVersion = installedVersion; self.previousVersion = previousVersion; self.runningVersion = runningVersion
            self.wasRunning = wasRunning; self.restarted = restarted
        }

        public var summary: String {
            var text = "Installed ymuxd \(installedVersion)" + (previousVersion.map { $0 == installedVersion ? " (was the same version)" : " (was \($0))" } ?? "") + "."
            if let runningVersion {
                if runningVersion != installedVersion { text += " The host is still running ymuxd \(runningVersion)." }
                else if restarted { text += " Restarted ymuxd \(runningVersion), which ended its agents' running turns." }
                else if !wasRunning { text += " Started ymuxd \(runningVersion)." }
                else { text += " It was already running this version." }
            } else { text += " Couldn't verify the running version." }
            if agentUpdateStatus == 0 { text += " Agent update hook completed." }
            else if agentUpdateStatus != 3 { text += " Agent update failed; see the install log." }
            return text
        }
    }

    public struct CommandOutput: Sendable, Equatable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
        public init(status: Int32, stdout: String, stderr: String = "") { self.status = status; self.stdout = stdout; self.stderr = stderr }
    }

    public enum InstallError: LocalizedError, Equatable {
        case notARemoteHost(String)
        case download(URL, String)
        case noChecksum(String)
        case checksumMismatch(file: String, expected: String, actual: String)
        case unsupportedPlatform(String)
        case wrongVersion(expected: String, reported: String)
        case runningVersion(expected: String, reported: String?, status: Int32)
        case remote(command: String, status: Int32, message: String)

        public var errorDescription: String? {
            switch self {
            case .notARemoteHost(let command): return "“\(command)” doesn't end with `ymuxd connect`, so ymux can't tell how to run commands on that host."
            case .download(let url, let reason): return "Couldn't download \(url.absoluteString): \(reason)"
            case .noChecksum(let name): return "\(YmuxdInstaller.checksumsName) has no checksum for \(name)."
            case .checksumMismatch(let file, let expected, let actual): return "\(file) doesn't match its checksum (\(actual), expected \(expected)). Nothing was replaced."
            case .unsupportedPlatform(let platform): return "The host is \(platform.isEmpty ? "an unknown platform" : platform); ymuxd is built for \(YmuxdInstaller.platform)."
            case .wrongVersion(let expected, let reported): return "The downloaded ymuxd reports “\(reported)”, not version \(expected). Nothing was replaced."
            case .runningVersion(let expected, let reported, let status):
                let detail = reported.map { "The host is running ymuxd \($0)." } ?? "No ready server reported its version (status \(status))."
                return "Installed ymuxd \(expected). \(detail) Check ymuxd status and ymuxd.log on the host."
            case .remote(let command, let status, let message): return "`\(command)` failed on the host (exit status \(status))" + (message.isEmpty ? "." : ": \(message)")
            }
        }
    }

    /// Runs `arguments[0]` with the rest as arguments and `input` on its stdin.
    public typealias RunCommand = @Sendable (_ arguments: [String], _ input: Data?) async throws -> CommandOutput
    public typealias Download = @Sendable (URL) async throws -> Data

    public var run: RunCommand
    public var download: Download
    /// The local shell commands go through; a login shell, so Homebrew's `coder` and `ssh` are on PATH from Finder too.
    public var shell = "/bin/zsh"
    /// What the host's `uname -sm` must say; tests replace it.
    public var expectedPlatform = YmuxdInstaller.platform

    public init(run: @escaping RunCommand = YmuxdInstaller.runProcess, download: @escaping Download = YmuxdInstaller.urlSessionDownload) {
        self.run = run; self.download = download
    }

    // MARK: parsing

    /// The command prefix that runs a command on the host of `connectCommand`: its words before the
    /// trailing `ymuxd connect` (or `<path>/ymuxd connect`). `coder ssh ws -- …` keeps its `--`.
    public static func runner(forConnectCommand connectCommand: String) -> String? {
        let command = connectCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = command.split(whereSeparator: \.isWhitespace)
        guard words.count >= 3, words[words.count - 1] == "connect" else { return nil }
        let binary = words[words.count - 2]
        // The path may be quoted, so that this Mac's shell leaves its `~` alone.
        let path = binary.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        guard path == "ymuxd" || path.hasSuffix("/ymuxd") else { return nil }
        let runner = command[..<binary.startIndex].trimmingCharacters(in: .whitespaces)
        return runner.isEmpty ? nil : runner
    }

    public static func releaseAssetURLs(version: String) -> (binary: URL, checksums: URL) {
        let base = URL(string: "https://github.com/yixunx/ymux/releases/download/v\(version)/")!
        return (base.appendingPathComponent(assetName), base.appendingPathComponent(checksumsName))
    }

    /// The SHA-256 for `name` in a `sha256sum`-style list (`<hex>  <name>`, or `<hex> *<name>` for binary mode).
    public static func checksum(in checksums: String, for name: String = assetName) -> String? {
        for line in checksums.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2 else { continue }
            var file = fields[1].trimmingCharacters(in: .whitespaces)
            if file.hasPrefix("*") { file.removeFirst() }
            let hash = fields[0].lowercased()
            if file == name, isSHA256(hash) { return hash }
        }
        return nil
    }

    /// The version in `ymuxd version` output: `ymuxd 0.9.0 (abc1234)`.
    public static func version(fromVersionOutput output: String) -> String? {
        let words = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        return words.count >= 2 && words[0] == "ymuxd" ? String(words[1]) : nil
    }

    /// The running server's version in `ymuxd status` output: its `host <name>, ymux <version>, protocol <n>` line.
    public static func runningVersion(fromStatus output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("host ") {
            guard let range = line.range(of: ", ymux ") else { continue }
            let rest = line[range.upperBound...]
            let version = rest.prefix { $0 != "," && !$0.isWhitespace }
            if !version.isEmpty { return String(version) }
        }
        return nil
    }

    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func isSHA256(_ text: String) -> Bool { text.count == 64 && text.allSatisfy(\.isHexDigit) }

    // MARK: installing

    /// Installs `source` on the host that `connectCommand` reaches and starts it, or restarts a running
    /// ymuxd of another version. `version` names the release to download, and the version a release's
    /// binary must report.
    public func install(connectCommand: String, version: String, source: Source = .release,
                        progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Result {
        guard let runner = Self.runner(forConnectCommand: connectCommand) else { throw InstallError.notARemoteHost(connectCommand) }
        let (binary, expected) = try await fetch(version: version, source: source, progress: progress)
        let remote = Remote(installer: self, runner: runner)

        progress("Checking the host")
        let platform = try await remote.check("uname -sm").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard platform == expectedPlatform else { throw InstallError.unsupportedPlatform(platform) }
        let status = try await remote.run("\(Self.remoteBinary) status")
        let wasRunning = status.status == 0
        let running = wasRunning ? Self.runningVersion(fromStatus: status.stdout) : nil
        var previous = running
        if !wasRunning {
            let old = try await remote.run("[ -x \(Self.remoteBinary) ] && \(Self.remoteBinary) version")
            if old.status == 0 { previous = Self.version(fromVersionOutput: old.stdout) }
        }

        progress("Copying ymuxd (\(ByteCountFormatter.string(fromByteCount: Int64(binary.count), countStyle: .file)))")
        let copied = try await remote.check("mkdir -p \"$HOME/.local/bin\" && cat > \(Self.remoteNew) && chmod 755 \(Self.remoteNew) && sha256sum \(Self.remoteNew)", input: binary)
        let remoteSum = String(copied.stdout.split(whereSeparator: \.isWhitespace).first ?? "").lowercased()
        guard remoteSum == expected else {
            _ = try? await remote.run("rm -f \(Self.remoteNew)")
            throw InstallError.checksumMismatch(file: "The copy on the host", expected: expected, actual: remoteSum)
        }
        let reported = try await remote.check("\(Self.remoteNew) version").stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let installed = Self.version(fromVersionOutput: reported), source != .release || installed == version else {
            _ = try? await remote.run("rm -f \(Self.remoteNew)")
            throw InstallError.wrongVersion(expected: version, reported: reported)
        }
        // A rename: a running ymuxd keeps the file it started from.
        _ = try await remote.check("mv -f \(Self.remoteNew) \(Self.remoteBinary)")

        progress("Updating the host's agent CLIs")
        let agentStatus: Int32
        do {
            let agents = try await remote.run("\(Self.remoteBinary) update-agents")
            agentStatus = agents.status
            for text in [agents.stdout, agents.stderr] where !text.isEmpty { progress(text.trimmingCharacters(in: .newlines)) }
            if ![0, 3].contains(agentStatus) { progress("Agent update failed (status \(agentStatus)); continuing ymuxd update.") }
        } catch {
            agentStatus = 1
            progress("Agent update failed: \(error.localizedDescription); continuing ymuxd update.")
        }

        // The first status is only a snapshot. Even if serve was down, an old
        // supervisor may be backing off or connect may have started one during
        // the copy. It keeps executing its original inode after the rename (#543).
        let restarted = wasRunning && running != installed
        if running != installed {
            progress(restarted ? "Restarting ymuxd as \(installed); its agents' running turns end" : "Stopping any old supervisor and starting ymuxd \(installed)")
            _ = try await remote.check("\(Self.remoteBinary) stop && \(Self.remoteBinary) ensure-running")
        }
        // ensure-running only established that the socket accepted a connection.
        // Verify a live hello even when the initial version matched.
        let final = try await remote.run("\(Self.remoteBinary) status")
        let after = final.status == 0 ? Self.runningVersion(fromStatus: final.stdout) : nil
        guard after == installed else {
            throw InstallError.runningVersion(expected: installed, reported: after, status: final.status)
        }
        progress("Verified that the host is running ymuxd \(installed)")
        var result = Result(installedVersion: installed, previousVersion: previous, runningVersion: after, wasRunning: wasRunning, restarted: restarted)
        result.agentUpdateStatus = agentStatus
        return result
    }

    /// The binary and its expected SHA-256, checked here before anything reaches the host.
    func fetch(version: String, source: Source, progress: @Sendable (String) -> Void) async throws -> (Data, String) {
        switch source {
        case .release:
            let urls = Self.releaseAssetURLs(version: version)
            progress("Downloading ymuxd \(version)")
            let sums = String(decoding: try await download(urls.checksums), as: UTF8.self)
            guard let expected = Self.checksum(in: sums) else { throw InstallError.noChecksum(Self.assetName) }
            let binary = try await download(urls.binary)
            let actual = Self.sha256(binary)
            guard actual == expected else { throw InstallError.checksumMismatch(file: "The downloaded \(Self.assetName)", expected: expected, actual: actual) }
            return (binary, expected)
        case .file(let url, let sha256):
            let binary = try Data(contentsOf: url)
            let actual = Self.sha256(binary)
            if let expected = sha256?.lowercased(), expected != actual {
                throw InstallError.checksumMismatch(file: url.path, expected: expected, actual: actual)
            }
            return (binary, actual)
        }
    }

    /// Runs commands on the host as `<shell> -lc "<runner> '<command>'"`.
    struct Remote {
        let installer: YmuxdInstaller
        let runner: String

        func run(_ command: String, input: Data? = nil) async throws -> CommandOutput {
            try await installer.run([installer.shell, "-lc", runner + " " + CodexHost.quote(command)], input)
        }

        func check(_ command: String, input: Data? = nil) async throws -> CommandOutput {
            let output = try await run(command, input: input)
            guard output.status == 0 else {
                throw InstallError.remote(command: command, status: output.status, message: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return output
        }
    }

    // MARK: defaults

    public static let urlSessionDownload: Download = { url in
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(from: url) }
        catch { throw InstallError.download(url, error.localizedDescription) }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw InstallError.download(url, "HTTP \(http.statusCode)")
        }
        return data
    }

    /// Runs a process to completion, feeding `input` while reading its output. Cancelling the task terminates it.
    public static let runProcess: RunCommand = { arguments, input in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        let output = Pipe(), errors = Pipe(), stdin = Pipe()
        process.standardOutput = output; process.standardError = errors
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CommandOutput, Error>) in
                DispatchQueue.global().async {
                    do { try process.run() } catch { continuation.resume(throwing: error); return }
                    let group = DispatchGroup(), stderr = Collected()
                    DispatchQueue.global().async(group: group) { stderr.data = errors.fileHandleForReading.readDataToEndOfFile() }
                    if let input {
                        let writer = stdin.fileHandleForWriting
                        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)  // a child that exits early returns EPIPE, not SIGPIPE
                        DispatchQueue.global().async(group: group) { try? writer.write(contentsOf: input); try? writer.close() }
                    }
                    let stdout = output.fileHandleForReading.readDataToEndOfFile()
                    group.wait(); process.waitUntilExit()
                    continuation.resume(returning: CommandOutput(status: process.terminationStatus, stdout: String(decoding: stdout, as: UTF8.self), stderr: String(decoding: stderr.data, as: UTF8.self)))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private final class Collected: @unchecked Sendable { var data = Data() }
}
