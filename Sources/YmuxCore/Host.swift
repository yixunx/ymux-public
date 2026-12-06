import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct HostRecord: Codable {
    public var endpoint: String
    public var pid: Int32
    public var executable: String
    public var version: String
    public var instanceID: String
}
@MainActor public final class CodexHost {
    public let directory: URL
    public private(set) var record: HostRecord?
    private var process: Process?
    public var tokenURL: URL { directory.appendingPathComponent("host-token") }
    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: directory.appendingPathComponent("host.json")) { record = try? JSONDecoder().decode(HostRecord.self, from: data) }
    }
    nonisolated public static func defaultExecutable() -> String {
        #if os(Linux)
        // npm's global prefix, a user install or anything else on PATH; no Homebrew.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path: [String] = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/codex" }
        for p in ["/usr/local/bin/codex", "/usr/bin/codex", home + "/.local/bin/codex"] + path where FileManager.default.isExecutableFile(atPath: p) { return p }
        return "/usr/local/bin/codex"
        #else
        for p in ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"] where FileManager.default.isExecutableFile(atPath: p) { return p }
        return "/opt/homebrew/bin/codex"
        #endif
    }
    nonisolated static func missingMessage(_ executable: String) -> String {
        "Codex isn't installed at \(executable). Install it and run `codex login`, set its path in Settings → Advanced, or choose a Claude Code model."
    }
    public var isRunning: Bool { record.map { kill($0.pid, 0) == 0 } ?? false }
    public var token: String { (try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? "" }
    public func connect(_ client: RPCClient, executable: String, identity: CodexClientIdentity = .codexDefault) async throws {
        if let r = record {
            do { try await client.connect(endpoint: r.endpoint, token: token, identity: identity); return }
            catch {
                client.disconnect()
                if kill(r.pid, 0) == 0 { throw YmuxError.message("Saved Codex host is still alive but unavailable. Retry connection; ymux will not duplicate or kill an unverified host.") }
                record = nil
            }
        }
        let environment = try await Task.detached(priority: .userInitiated) { try ShellEnvironment.load() }.value
        try launch(executable: executable, environment: environment)
        var last: Error = YmuxError.message("Host failed to start")
        for _ in 0..<30 {
            guard let r = record else { break }
            do { try await client.connect(endpoint: r.endpoint, token: token, identity: identity); return }
            catch { last = error; client.disconnect(); try? await Task.sleep(nanoseconds: 200_000_000) }
            if process?.isRunning == false { break }
        }
        throw last
    }
    func launch(executable: String, environment: [String: String]) throws {
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw YmuxError.message(Self.missingMessage(executable)) }
        let token = UUID().uuidString + UUID().uuidString
        try Data(token.utf8).write(to: tokenURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        let port = try freePort()
        let arguments = ["app-server", "--listen", "ws://127.0.0.1:\(port)", "--ws-auth", "capability-token", "--ws-token-file", tokenURL.path]
        var env = environment
        env["PATH"] = Self.executableSearchPath(executable: executable, inheritedPath: environment["PATH"])
        let log = directory.appendingPathComponent("host.log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let p = Process(); p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let handle = try FileHandle(forWritingTo: log); p.standardOutput = handle; p.standardError = handle
        try p.run(); process = p
        let pid = p.processIdentifier
        let v = Process(); let output = Pipe(); v.executableURL = URL(fileURLWithPath: executable); v.arguments = ["--version"]; v.environment = env; v.standardOutput = output; v.standardError = FileHandle.nullDevice
        try v.run(); let version = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"; v.waitUntilExit()
        record = HostRecord(endpoint: "ws://127.0.0.1:\(port)", pid: pid, executable: executable, version: version, instanceID: UUID().uuidString)
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("host.json"), options: .atomic)
    }
    public func stopOwned() throws {
        guard let r = record else { return }
        if let process, process.isRunning { process.terminate() }
        else if kill(r.pid, 0) == 0 {
            try verifyOwnership(r)
            kill(r.pid, SIGTERM)
        }
        // Do not remove ownership metadata until the caller verifies the host is gone.
    }
    private func verifyOwnership(_ r: HostRecord) throws {
        let cmd = processCommandLine(r.pid) ?? ""
        guard cmd.contains("app-server"), cmd.contains(tokenURL.path), cmd.contains(r.endpoint) else { throw YmuxError.message("Cannot verify ownership of the saved host; not stopping it") }
    }
    public enum StopOutcome: Equatable {
        /// There was no host, or it had already exited.
        case notRunning
        /// It exited within the grace.
        case exited
        /// It didn't stop within the grace but did on SIGHUP.
        case hungUp
        /// It got SIGKILL and is gone.
        case killed
        /// It's still there after SIGKILL (a process stuck in the kernel), or it can't be verified as ours.
        case stillRunning(String)
    }
    /// ymuxd's stop, after its turns are interrupted: asks the host to stop, gives it
    /// `grace` seconds, then SIGHUP and `hangupWait` seconds, then SIGKILL, and clears the
    /// record once it's gone.
    ///
    /// The signal that asks: SIGTERM to the host this run started; SIGTERM and SIGINT to
    /// one saved by an earlier run (adopted after a crash), after checking its command
    /// line. SIGHUP and SIGKILL are for a host that doesn't stop.
    public func stop(grace: TimeInterval = 3, hangupWait: TimeInterval = 1, killWait: TimeInterval = 2) async -> StopOutcome {
        guard let r = record else { return .notRunning }
        let ownProcess = process
        func gone() -> Bool {
            if let ownProcess { return !ownProcess.isRunning }
            return kill(r.pid, 0) != 0
        }
        func wait(_ seconds: TimeInterval) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !gone() {
                if Date() >= deadline { return false }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return true
        }
        func clear() { record = nil; process = nil; try? FileManager.default.removeItem(at: directory.appendingPathComponent("host.json")) }
        if gone() { clear(); return .notRunning }
        if let ownProcess { ownProcess.terminate() }
        else {
            do { try verifyOwnership(r) } catch { return .stillRunning(error.localizedDescription) }
            kill(r.pid, SIGTERM); kill(r.pid, SIGINT)
        }
        if await wait(grace) { clear(); return .exited }
        kill(r.pid, SIGHUP)
        if await wait(hangupWait) { clear(); return .hungUp }
        kill(r.pid, SIGKILL)
        if await wait(killWait) { clear(); return .killed }
        return .stillRunning("Codex host \(r.pid) is still running after SIGKILL")
    }
    public func clearStoppedRecord() throws {
        if let r = record, kill(r.pid, 0) == 0 { throw YmuxError.message("Codex host has not exited yet") }
        record = nil; process = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("host.json"))
    }
    nonisolated static func executableSearchPath(executable: String, inheritedPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        // Finder-launched apps do not inherit an interactive shell's PATH. The
        // npm Codex entry point uses /usr/bin/env node, including inside Ghostty.
        let paths = [URL(fileURLWithPath: executable).deletingLastPathComponent().path]
            + (inheritedPath ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen: Set<String> = []
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }
    /// `loginShell` false: the script runs under `scriptShell` (`zsh -f` on macOS) with
    /// the login environment already supplied by the caller (embedded terminals, #209).
    /// An external terminal can't receive it in memory, so it starts a login shell
    /// instead (macOS only). The embedded script is POSIX sh, so Linux runs it with `/bin/sh`.
    public func terminalCommand(threadID: String, cwd: String, endpoint: String? = nil, startBlank: Bool = false, loginShell: Bool = true) throws -> String {
        guard let r = record else { throw YmuxError.message("No host") }
        // The remote client also reads Codex configuration. Source the same login
        // shell exports, without embedding credentials in its on-disk command file.
        let fallback = Self.executableSearchPath(executable: r.executable)
        // A blank thread has no persisted rollout for the resume screen. The
        // session relay binds the fresh terminal thread without sending a turn.
        let mode = startBlank ? "" : "resume "
        let conversation = startBlank ? "" : " " + Self.quote(threadID)
        let command = "export PATH=\(Self.quote(URL(fileURLWithPath: r.executable).deletingLastPathComponent().path)):\"$PATH\":\(Self.quote(fallback))\ncd \(Self.quote(cwd)) || exit 1\nexport YMUX_CODEX_TOKEN=\"$(cat \(Self.quote(tokenURL.path)))\"\nexec \(Self.quote(r.executable)) \(mode)--remote \(Self.quote(endpoint ?? r.endpoint)) --remote-auth-token-env YMUX_CODEX_TOKEN\(conversation)"
        if !loginShell { return "#!" + Self.scriptShell + "\n" + command + "\n" }
        return "#!/bin/zsh\nexec \(Self.quote(ShellEnvironment.shell)) -ilc \(Self.quote(command))\n"

    }
    /// The shell command line that runs an embedded terminal's script without startup
    /// files (#209), followed by the script's path: `zsh -f` on macOS, as always; POSIX sh
    /// on Linux, where zsh may be missing (a Coder workspace's Ubuntu has none by default).
    nonisolated public static var scriptShell: String {
        #if os(macOS)
        "/bin/zsh -f"
        #else
        "/bin/sh"
        #endif
    }
    nonisolated public static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { throw YmuxError.message("Socket allocation failed") }; defer { close(fd) }
        #if canImport(Darwin)
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = 0
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        #else
        // Linux's sockaddr_in has no sin_len.
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = 0
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { posixBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        #endif
        guard result == 0 else { throw YmuxError.message("Cannot bind loopback socket") }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        return UInt16(bigEndian: address.sin_port)
    }
}

/// A process's command line, to check a saved host is ours before signalling it.
func processCommandLine(_ pid: pid_t) -> String? {
    #if os(Linux)
    // /proc, as a server may have no ps.
    guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline"), !data.isEmpty else { return nil }
    return String(decoding: data.map { $0 == 0 ? 0x20 : $0 }, as: UTF8.self)
    #else
    let check = Process(), out = Pipe()
    check.executableURL = URL(fileURLWithPath: "/bin/ps"); check.arguments = ["-p", String(pid), "-o", "command="]; check.standardOutput = out
    guard (try? check.run()) != nil else { return nil }
    let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    check.waitUntilExit()
    return text.isEmpty ? nil : text
    #endif
}
