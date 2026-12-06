import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Runs a command for guided reviews with a hard deadline (#188 review F9).
///
/// The command gets its own process group. When the deadline passes (or its
/// output passes the limit) the whole group gets SIGTERM, then SIGKILL after a
/// short grace, so a helper that ignores SIGTERM (a stuck ssh or remote helper)
/// can't keep the read going. stdout and stderr are read together with poll(),
/// each with its own size limit, and the read ends at a final deadline even if
/// something outside the group still holds a pipe open.
enum ReviewProcess {
    struct Result {
        var status: Int32
        var output: Data
        var errors: Data
        var timedOut = false
        var tooLarge = false
        /// The caller's `ProcessCancel` stopped it.
        var cancelled = false
    }

    /// How long SIGTERM gets before SIGKILL, and SIGKILL before ymux stops reading.
    static let grace: TimeInterval = 1

    /// `directory`: the working directory (default: the app's). `cancel`: stops the group early,
    /// as a timeout does (a revoked trigger).
    static func run(_ executable: String, _ arguments: [String], environment: [String: String], input: Data? = nil, directory: String? = nil,
                    timeout: TimeInterval, outputLimit: Int, errorLimit: Int = 64 * 1024, cancel: ProcessCancel? = nil) throws -> Result {
        var stdinPipe: [Int32] = [-1, -1], stdoutPipe: [Int32] = [-1, -1], stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else { throw YmuxError.message("Couldn't start git: no pipes") }
        if input != nil, pipe(&stdinPipe) != 0 { throw YmuxError.message("Couldn't start git: no pipes") }
        let devNull = input == nil ? open("/dev/null", O_RDONLY) : -1
        defer { for fd in [stdinPipe[0], stdinPipe[1], stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1], devNull] where fd >= 0 { close(fd) } }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, input == nil ? devNull : stdinPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        // Own process group; default signal handling; no other descriptors of the app.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none); sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        #endif

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for p in argv + envp { free(p) } }
        var pid: pid_t = 0
        #if canImport(Darwin)
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        #else
        let spawned = LinuxSpawn.spawn(&pid, executable, argv: argv, envp: envp,
                                       stdio: [.dup(input == nil ? devNull : stdinPipe[0]), .dup(stdoutPipe[1]), .dup(stderrPipe[1])], directory: directory, resetSignals: true)
        #endif
        guard spawned == 0 else { throw YmuxError.message("Couldn't start \(executable): \(String(cString: strerror(spawned)))") }
        // The parent keeps only its own ends.
        close(stdoutPipe[1]); stdoutPipe[1] = -1
        close(stderrPipe[1]); stderrPipe[1] = -1
        if input != nil { close(stdinPipe[0]); stdinPipe[0] = -1 }

        if let input {
            let fd = stdinPipe[1]
            stdinPipe[1] = -1
            #if canImport(Darwin)
            _ = fcntl(fd, F_SETNOSIGPIPE, 1) // a closed pipe returns EPIPE instead of killing the app
            #else
            ignoreBrokenPipes
            #endif
            DispatchQueue.global().async {
                input.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                        if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { break }
                    }
                }
                close(fd)
            }
        }

        var result = Result(status: -1, output: Data(), errors: Data())
        let out = stdoutPipe[0], err = stderrPipe[0]
        for fd in [out, err] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        var open = [out: true, err: true]
        let start = Date()
        var termAt: Date?, killAt: Date?, giveUpAt: Date?
        func stop(_ now: Date) {
            if termAt == nil { termAt = now; kill(-pid, SIGTERM) }
        }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while open.values.contains(true) {
            let now = Date()
            if termAt == nil, now.timeIntervalSince(start) >= timeout { result.timedOut = true; stop(now) }
            if termAt == nil, cancel?.isCancelled == true { result.cancelled = true; stop(now) }
            if let t = termAt, killAt == nil, now.timeIntervalSince(t) >= grace { killAt = now; kill(-pid, SIGKILL) }
            if let k = killAt, giveUpAt == nil, now.timeIntervalSince(k) >= grace { giveUpAt = now }
            if giveUpAt != nil { break }
            var fds = [out, err].filter { open[$0] == true }.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let deadline = termAt == nil ? start.addingTimeInterval(timeout) : (killAt ?? termAt!).addingTimeInterval(grace)
            let wait = max(10, Int32(min(1000, deadline.timeIntervalSince(Date()) * 1000)))
            let ready = poll(&fds, nfds_t(fds.count), wait)
            if ready < 0 { if errno == EINTR { continue }; break }
            for entry in fds where entry.revents != 0 {
                let n = read(entry.fd, &buffer, buffer.count)
                if n > 0 {
                    if entry.fd == out {
                        if result.output.count + n > outputLimit { result.tooLarge = true; stop(Date()) }
                        else { result.output.append(contentsOf: buffer[0..<n]) }
                    } else if result.errors.count < errorLimit {
                        result.errors.append(contentsOf: buffer[0..<min(n, errorLimit - result.errors.count)])
                    }
                } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                    open[entry.fd] = false
                }
            }
        }
        // Reap the command. If it was stopped, the rest of its group is killed
        // first, while its unreaped process still holds the group ID.
        var status: Int32 = 0
        if termAt != nil { kill(-pid, SIGKILL) }
        while true {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid || (reaped < 0 && errno != EINTR) { break }
            let now = Date()
            if termAt == nil, now.timeIntervalSince(start) >= timeout { result.timedOut = true; termAt = now; kill(-pid, SIGTERM) }
            if termAt == nil, cancel?.isCancelled == true { result.cancelled = true; termAt = now; kill(-pid, SIGTERM) }
            if let t = termAt, now.timeIntervalSince(t) >= grace { kill(-pid, SIGKILL); _ = waitpid(pid, &status, 0); break }
            usleep(5000)
        }
        result.status = (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
        return result
    }
}

/// Set from another thread to stop a `ReviewProcess.run` early.
final class ProcessCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}
