import Foundation
import Darwin

/// Starts ymux again after it quits (#289), so the phone can restart the Mac app with one
/// command. The app can't open itself while it runs: a second instance would find the data
/// folder locked. So at the end of its normal quit it starts this small shell script,
/// detached, which waits for the app's process to exit and then runs `open` on the app's
/// bundle path. That is where an install put the new version (the running build lives on
/// under `replaced-bundles`), so the new version starts. Each step goes to a log.
public enum AppRelauncher {
    /// The relauncher: `sh -c script ymux-relauncher <pid> <log> <timeout> <command…>`.
    /// It polls the PID every 0.2 s for at most `timeout` seconds (an app that never quits
    /// isn't opened later by surprise), then runs the command, up to three times.
    public static let script = #"""
    pid=$1; log=$2; timeout=$3; shift 3
    say() { printf '%s relauncher[%s]: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$$" "$1" >> "$log"; }
    say "waiting for ymux (pid $pid) to quit"
    ticks=0
    while kill -0 "$pid" 2>/dev/null; do
      ticks=$((ticks + 1))
      if [ "$ticks" -gt $((timeout * 5)) ]; then say "pid $pid is still running after ${timeout}s; not relaunching"; exit 2; fi
      sleep 0.2
    done
    say "pid $pid quit after about $((ticks / 5))s; running: $*"
    for attempt in 1 2 3; do
      if "$@" >> "$log" 2>&1; then say "relaunched (attempt $attempt)"; exit 0; fi
      say "attempt $attempt failed"
      sleep 2
    done
    say "giving up: open ymux on the Mac"; exit 1
    """#

    /// How long the relauncher waits for the app to quit.
    public static let defaultTimeout = 60

    /// `/bin/sh`'s arguments for the relauncher.
    public static func arguments(pid: pid_t, log: URL, timeout: Int = defaultTimeout, command: [String]) -> [String] {
        ["-c", script, "ymux-relauncher", String(pid), log.path, String(timeout)] + command
    }

    /// `open` for the bundle. `background` (a restart from the phone) keeps it from taking
    /// the Mac's focus; `environment` reaches the new process (`open --env`).
    public static func openCommand(bundle: URL, environment: [String: String], background: Bool) -> [String] {
        var command = ["/usr/bin/open"]
        if background { command.append("-g") }
        for (name, value) in environment.sorted(by: { $0.key < $1.key }) { command += ["--env", "\(name)=\(value)"] }
        return command + [bundle.path]
    }

    /// The `YMUX_*` settings this process was started with (a data folder from
    /// `YMUX_DATA_DIR`, say), so the new process starts the same way. `open` would otherwise
    /// start it with launchd's environment.
    public static func carriedEnvironment(_ environment: [String: String], dropping: Set<String> = []) -> [String: String] {
        environment.filter { $0.key.hasPrefix("YMUX_") && !dropping.contains($0.key) }
    }

    /// Starts the relauncher for `pid` and returns its PID.
    @discardableResult
    public static func start(pid: pid_t = getpid(), log: URL, timeout: Int = defaultTimeout, command: [String]) throws -> pid_t {
        try spawnDetached("/bin/sh", arguments(pid: pid, log: log, timeout: timeout, command: command))
    }

    /// Spawns a process that outlives this one: its own session (so nothing aimed at the
    /// app's process group reaches it), no descriptors inherited but /dev/null for standard
    /// input and output (it mustn't keep the app's data lock, sockets or listener open after
    /// the app exits), and default signal handling.
    @discardableResult
    public static func spawnDetached(_ executable: String, _ arguments: [String]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals); sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid = pid_t()
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        guard status == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Couldn't start the relauncher: \(String(cString: strerror(status)))"]) }
        return pid
    }
}

/// The running and installed versions a restart talks about (#289).
public enum InstalledVersion {
    /// Each is (version, build, commit). "0.195.0 (build 412)", and the installed one when
    /// it differs. Development builds can share a version and build; the commit (7
    /// characters, "+" for uncommitted changes) then tells them apart.
    public static func describe(running: (String, String, String), installed: (String, String, String)?) -> (running: String, installed: String?) {
        let plain = version(running.0, running.1)
        guard let installed, installed != running else { return (plain, nil) }
        if (installed.0, installed.1) != (running.0, running.1) { return (plain, version(installed.0, installed.1)) }
        func commit(_ c: String) -> String { String(c.prefix(7)) + (c.hasSuffix("-dirty") ? "+" : "") }
        return ("\(running.0) (build \(running.1), \(commit(running.2)))", "\(installed.0) (build \(installed.1), \(commit(installed.2)))")
    }
    public static func version(_ short: String, _ build: String) -> String { "\(short) (build \(build))" }
}

/// `<data>/restart.log`: each restart's request, quit and relaunch, and the new process's
/// start, so a restart that didn't come back can be explained. Kept under 256 KB.
public enum RestartLog {
    public static let fileName = "restart.log"
    public static let limit = 256 * 1024

    public static func append(_ message: String, to file: URL, now: Date = Date()) {
        let formatter = ISO8601DateFormatter()
        let line = Data("\(formatter.string(from: now)) ymux[\(getpid())]: \(message)\n".utf8)
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: file.path)[.size] as? Int), size > limit,
           let data = try? Data(contentsOf: file) {
            // Keep the newest quarter, from a line start.
            let tail = data.suffix(limit / 4)
            let start = tail.firstIndex(of: UInt8(ascii: "\n")).map { tail.index(after: $0) } ?? tail.startIndex
            try? Data(tail[start...]).write(to: file, options: .atomic)
        }
        if !manager.fileExists(atPath: file.path) { manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }
}
