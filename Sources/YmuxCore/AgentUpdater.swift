import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Runs on the host, from the newly installed ymuxd, before its server is started.
/// The App and deploy-ymuxd.sh both call `ymuxd update-agents`.
public enum AgentUpdater {
    public static let timeout: TimeInterval = 600
    /// 0 = updated, 3 = no executable hook, 1 = failure, 124 = timed out.
    public static func run(stateDirectory: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                           timeout: TimeInterval = timeout, output: (String) -> Void) -> Int32 {
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let config = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        let hook = config + "/ymux/update-agents"
        guard FileManager.default.isExecutableFile(atPath: hook) else {
            output("No executable agent update hook at \(hook); agent CLIs did not change.")
            do {
                let database = stateDirectory.appendingPathComponent("ymux.sqlite")
                let settings = FileManager.default.fileExists(atPath: database.path) ? try Store.readOnlySnapshot(database).settings : Settings()
                let agentEnvironment = try ShellEnvironment.load(shell: environment["SHELL"] ?? ShellEnvironment.shell, base: environment)
                let paths = [("Codex", settings.codexExecutable),
                             ("Claude Code", Settings.toolPath(settings.claudeExecutable ?? ClaudeCatalog.defaultExecutable)),
                             ("Pi", Settings.toolPath(settings.piExecutable ?? PiCatalog.executable(environment: agentEnvironment)))]
                for (name, path) in paths {
                    output("\(name): \(path) --version")
                    do {
                        let status = try execute(path, arguments: ["--version"], environment: agentEnvironment, timeout: 15, output: output)
                        if status != 0 { output("\(name) version query failed (status \(status)).") }
                    } catch { output("\(name) version query failed: \(error.localizedDescription)") }
                }
            } catch { output("Could not read ymuxd's agent paths or environment: \(error.localizedDescription)") }
            return 3
        }
        output("Running agent update hook: \(hook) (timeout \(Int(timeout)) seconds)")
        var tail: [String] = []
        do {
            let status = try execute(hook, arguments: [], environment: environment, timeout: timeout) { line in
                output(line); tail.append(line); if tail.count > 10 { tail.removeFirst() }
            }
            if status == 0 { output("Agent update hook completed."); return 0 }
            output(status == 124 ? "Agent update failed: hook timed out after \(Int(timeout)) seconds; continuing ymuxd update." : "Agent update failed: hook exited with status \(status); continuing ymuxd update.")
            if !tail.isEmpty { output("Last hook output:\n" + tail.joined(separator: "\n")) }
            return status == 124 ? 124 : 1
        } catch {
            output("Agent update failed: \(error.localizedDescription); continuing ymuxd update.")
            return 1
        }
    }

    /// An isolated process group, closed stdin, merged output and a deadline. Kill
    /// the entire group before reaping, including a hook's grandchildren holding stdout.
    static func execute(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, output: (String) -> Void) throws -> Int32 {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw YmuxError.message("Cannot open the agent update log pipe") }
        let (readFD, writeFD) = (fds[0], fds[1])
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?; posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addinherit_np(&actions, fd) }
        #endif
        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        #if canImport(Darwin)
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp)
        #else
        let spawned = LinuxSpawn.spawn(&pid, executable, argv: argv, envp: envp, stdio: [.open("/dev/null", O_RDONLY), .dup(writeFD), .dup(writeFD)], directory: environment["HOME"] ?? "/tmp", resetSignals: false)
        #endif
        close(writeFD)
        guard spawned == 0 else { close(readFD); throw YmuxError.message("Cannot run \(executable): \(String(cString: strerror(spawned)))") }
        defer { close(readFD) }
        _ = fcntl(readFD, F_SETFL, O_NONBLOCK)
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 8192), pending = Data(), timedOut = false
        func drain() {
            // Bound each pass too: a noisy child must not prevent checking the deadline.
            for _ in 0..<32 {
                #if canImport(Darwin)
                let count = Darwin.read(readFD, &buffer, buffer.count)
                #else
                let count = posixRead(readFD, &buffer, buffer.count)
                #endif
                guard count > 0 else { break }
                pending.append(contentsOf: buffer.prefix(count))
                while let newline = pending.firstIndex(of: 10) {
                    output(String(decoding: pending[..<newline], as: UTF8.self)); pending.removeSubrange(...newline)
                }
                if pending.count > 16_384 { output(String(decoding: pending, as: UTF8.self)); pending.removeAll(keepingCapacity: true) }
            }
        }
        while true {
            drain()
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == pid { break }
            if Date() >= deadline { timedOut = true; break }
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            _ = poll(&descriptor, 1, 20)
        }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        drain()
        if !pending.isEmpty { output(String(decoding: pending, as: UTF8.self)) }
        if timedOut { return 124 }
        return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }
}
