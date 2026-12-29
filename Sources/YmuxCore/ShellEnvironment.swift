import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Login-shell exports are held only in memory, never written to diagnostics or settings.
enum ShellEnvironment {
    static var shell: String {
        let candidate = ProcessInfo.processInfo.environment["SHELL"] ?? UserAccount.current()?.shell ?? "/bin/zsh"
        return candidate.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: candidate) ? candidate : "/bin/zsh"
    }
    /// Runs the login shell once and returns its environment. The shell runs in
    /// its own process group, killed afterwards: a background job that startup
    /// files start would otherwise outlive it, since a shell without a terminal
    /// doesn't hang up its jobs when it exits (#209).
    static func load(shell: String = shell, base: [String: String] = ProcessInfo.processInfo.environment, timeout: TimeInterval = 10) throws -> [String: String] {
        let marker = "YMUX_ENV_" + UUID().uuidString
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw YmuxError.message("Cannot load the login shell environment. Check that your login shell can start normally.") }
        let (readFD, writeFD) = (fds[0], fds[1])
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?; posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        posix_spawn_file_actions_addchdir_np(&actions, FileManager.default.homeDirectoryForCurrentUser.path)
        // A new process group (its ID is the shell's PID) holds every job it starts.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addinherit_np(&actions, fd) }
        #endif
        let arguments = [shell, "-ilc", "printf '\\0" + marker + "\\0'; exec /usr/bin/env -0"]
        // Discovery and the Codex host also load this shell, outside the
        // terminal launch path. Don't pass on an enclosing agy connection.
        let environment = base.filter { !$0.key.hasPrefix("YMUX_AGY_") }.map { $0.key + "=" + $0.value }
        var argv = arguments.map { strdup($0) } + [nil]; var envp = environment.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        #if canImport(Darwin)
        let spawned = posix_spawn(&pid, shell, &actions, &attributes, &argv, &envp)
        #else
        // As above: its own process group, only 0, 1 and 2, in the home folder.
        let spawned = LinuxSpawn.spawn(&pid, shell, argv: argv, envp: envp, stdio: [.open("/dev/null", O_RDONLY), .dup(writeFD), .open("/dev/null", O_WRONLY)],
                                       directory: FileManager.default.homeDirectoryForCurrentUser.path, resetSignals: false)
        #endif
        close(writeFD)
        guard spawned == 0 else { close(readFD); throw YmuxError.message("Cannot load the login shell environment. Check that your login shell can start normally.") }
        var reaped = false; var status: Int32 = 0
        defer {
            // Kill the group before reaping the shell, so its ID can't be reused; once the
            // shell is reaped (below), its group ID may already belong to another process.
            if !reaped { kill(-pid, SIGKILL); _ = waitpid(pid, &status, 0) }
            close(readFD)
        }
        /// Whether the shell has exited, without reaping it.
        func exited() -> Bool {
            var info = siginfo_t()
            return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
        }
        _ = fcntl(readFD, F_SETFL, O_NONBLOCK)
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 8192)
        // Stop at the shell's exit rather than end of file: a background job can
        // keep the pipe open, while `env` has written everything before exiting.
        var done = false
        while !done {
            if Date() >= deadline { throw YmuxError.message("Loading the login shell environment timed out. Remove blocking prompts from shell startup, then reconnect Codex.") }
            let finished = exited()
            var count = 0
            repeat {
                #if canImport(Darwin)
                count = Darwin.read(readFD, &buffer, buffer.count)
                #else
                count = posixRead(readFD, &buffer, buffer.count)
                #endif
                if count > 0 {
                    data.append(contentsOf: buffer.prefix(count))
                    if data.count > 2 * 1024 * 1024 { throw YmuxError.message("Login shell output exceeded the environment limit. Check shell startup output.") }
                } else if count < 0 && errno != EAGAIN && errno != EINTR { throw YmuxError.message("Could not read the login shell environment.") }
            } while count > 0
            done = finished
            if !done { var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0); _ = poll(&descriptor, 1, 20) }
        }
        kill(-pid, SIGKILL)
        _ = waitpid(pid, &status, 0); reaped = true
        guard status == 0 else { throw YmuxError.message("Login shell environment failed to load. Check shell startup commands, then reconnect Codex.") }
        return try parse(data, marker: marker).filter { !$0.key.hasPrefix("YMUX_AGY_") }
    }
    static func parse(_ data: Data, marker: String) throws -> [String: String] {
        let prefix = Data(("\0" + marker + "\0").utf8)
        guard let range = data.range(of: prefix) else { throw YmuxError.message("Login shell did not return its environment. Check shell startup commands.") }
        var result: [String: String] = [:]
        for entry in data[range.upperBound...].split(separator: 0) {
            guard let text = String(data: Data(entry), encoding: .utf8), let separator = text.firstIndex(of: "=") else { continue }
            result[String(text[..<separator])] = String(text[text.index(after: separator)...])
        }
        guard result["PATH"] != nil else { throw YmuxError.message("Login shell returned an incomplete environment.") }
        return result
    }
}
