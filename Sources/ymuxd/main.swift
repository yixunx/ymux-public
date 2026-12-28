import Foundation
import YmuxCore
import YmuxProtocol
import YmuxAgyHooks
import CYmuxdCrashLog
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// ymuxd: ymux's host without the Mac app, for a Linux server such as a Coder workspace
// (docs/ymuxd.md). A Coordinator runs its agents on pseudo-terminals and serves the host
// API on an owner-only Unix socket; the Mac's ymux reaches it with
// `ssh <server> -- ymuxd connect`.

let usage = """
    usage: ymuxd <command>
      serve            run the host in the foreground (the supervisor starts it)
      supervise        run serve and restart it when it ends by itself (connect and ensure-running start it)
      connect          bridge stdin and stdout to the host API, starting the host if needed
      ensure-running   start the host unless it's running (for startup hooks)
      status           say whether the host is running and what it holds
      stop             stop the host and its supervisor as on SIGTERM: agents stop, everything is saved
      update-agents    run the optional host agent update hook (before starting ymuxd)
      version
    The data directory is $YMUXD_DATA, else $XDG_DATA_HOME/ymux, else ~/.local/share/ymux.
    """

struct Paths {
    let data: URL
    var socket: String { data.appendingPathComponent("ymuxd.sock").path }
    var lock: String { data.appendingPathComponent("ymuxd.lock").path }
    var pid: String { data.appendingPathComponent("ymuxd.pid").path }
    var log: String { data.appendingPathComponent("ymuxd.log").path }
    var supervisorLock: String { data.appendingPathComponent("ymuxd-supervisor.lock").path }
    var heartbeat: String { data.appendingPathComponent("ymuxd.heartbeat").path }
    var state: URL { data.appendingPathComponent("state") }
    var projects: URL { data.appendingPathComponent("projects") }

    static func resolve() -> Paths {
        let environment = ProcessInfo.processInfo.environment
        if let data = environment["YMUXD_DATA"], !data.isEmpty { return Paths(data: URL(fileURLWithPath: data)) }
        let base = environment["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory() + "/.local/share"
        return Paths(data: URL(fileURLWithPath: base).appendingPathComponent("ymux"))
    }
    func prepare() throws {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)
    }
    var runningPID: pid_t? {
        guard let text = try? String(contentsOfFile: pid, encoding: .utf8), let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0, kill(value, 0) == 0 else { return nil }
        return value
    }
    /// The supervisor that holds `supervisorLock`, as the lock itself says: no PID file that a
    /// reused PID could make wrong. Never ask from the supervisor: closing any descriptor of
    /// the lock file drops a process's own `fcntl` lock.
    var supervisorPID: pid_t? {
        let fd = open(supervisorLock, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var probe = wholeFileLock()
        guard fcntl(fd, F_GETLK, &probe) == 0, probe.l_type != Int16(F_UNLCK), probe.l_pid > 0 else { return nil }
        return probe.l_pid
    }
}

/// A write lock on a whole file, for `fcntl`.
func wholeFileLock() -> flock {
    var lock = flock()
    lock.l_type = Int16(F_WRLCK); lock.l_whence = Int16(SEEK_SET); lock.l_start = 0; lock.l_len = 0
    return lock
}

func logLine(_ message: String) -> String { "\(ISO8601DateFormatter().string(from: Date())) ymuxd[\(getpid())] \(message)\n" }
/// A line in the log, for `serve` and `supervise`, whose stderr is the log.
func log(_ message: String) {
    FileHandle.standardError.write(Data(logLine(message).utf8))
}
/// A line in the log from a command whose stderr isn't the log (`connect`, `stop`), when it
/// starts, wakes or stops the server, so the log says who did (#429).
func record(_ paths: Paths, _ message: String) {
    let fd = open(paths.log, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    let line = Array(logLine(message).utf8)
    _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    close(fd)
}
func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("ymuxd: \(message)\n".utf8)); exit(code)
}

/// Whether this process's exit was logged with its reason. `serve` and `supervise` log any
/// other `exit` (from a library, say) at exit, so no exit through `exit()` goes unrecorded.
nonisolated(unsafe) var exitLogged = false
func logUnexpectedExits() {
    atexit {
        guard !exitLogged else { return }
        log("exiting through exit() from an unexpected place (no reason was recorded)")
    }
}
/// Logs why this `serve` or `supervise` ends, then exits with `code`.
func quit(_ code: Int32, _ reason: String) -> Never {
    log(reason); exitLogged = true; exit(code)
}

/// Turns on the crash log (#429, CYmuxdCrashLog): a crash (SIGSEGV, SIGBUS, SIGILL, SIGTRAP,
/// SIGFPE, SIGABRT) writes what crashed, where, and a backtrace to this process's stderr, the
/// log, and then ends the process as before. `YMUXD_CORE_DIR` is where a core goes when the
/// system's core_pattern names a file (it can't move a core that core_pattern pipes to a program).
func installCrashLog() {
    #if os(Linux)
    let environment = ProcessInfo.processInfo.environment
    let coreDirectory = environment["YMUXD_CORE_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
    guard ymuxd_crash_log_install("\(BuildInfo.version) (\(BuildInfo.commit))", coreDirectory) == 0 else { return }
    let buildID = String(cString: ymuxd_crash_log_build_id())
    var line = "crash log: on" + (buildID.isEmpty ? "" : " (build id \(buildID))")
    if let coreDirectory {
        let pattern = (try? String(contentsOfFile: "/proc/sys/kernel/core_pattern", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        let limit = ymuxd_crash_log_core_size_limit()
        line += pattern.hasPrefix("|") || pattern.hasPrefix("/")
            ? "; YMUXD_CORE_DIR has no effect here: core_pattern is \(pattern)"
            : "; cores go to \(coreDirectory) (core_pattern \(pattern), core size limit \(limit < 0 ? "unlimited" : "\(limit) bytes"))"
    }
    log(line)
    #endif
}

/// For tests only: `YMUXD_TEST_CRASH=<kind>` makes `serve` crash `YMUXD_TEST_CRASH_DELAY` seconds
/// (0.5) after it starts, to check the crash log. Kinds: wild, null, bus, raise, main-overflow,
/// pthread-overflow, dispatch-overflow, swift-overflow (on a dispatch thread), swift-trap.
func scheduleTestCrash() {
    let environment = ProcessInfo.processInfo.environment
    guard let kind = environment["YMUXD_TEST_CRASH"], !kind.isEmpty else { return }
    let delay = environment["YMUXD_TEST_CRASH_DELAY"].flatMap(Double.init) ?? 0.5
    log("crashing on purpose in \(delay) s (YMUXD_TEST_CRASH=\(kind))")
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        switch kind {
        case "main-overflow": ymuxd_crash_log_test_crash("overflow")
        case "dispatch-overflow": DispatchQueue.global().async { ymuxd_crash_log_test_crash("overflow") }
        case "swift-overflow": DispatchQueue.global().async { _ = testRecursion(0) }
        case "swift-trap":
            DispatchQueue.global().async {
                let missing = ProcessInfo.processInfo.environment["YMUXD_TEST_CRASH_NO_SUCH_VALUE"].flatMap { Int($0) }
                log("unwrapped \(missing!)")
            }
        default: kind.withCString { ymuxd_crash_log_test_crash($0) }
        }
    }
}
/// Recursion the optimizer can't turn into a loop: each call goes through a variable.
nonisolated(unsafe) var testRecursionStep: (Int) -> Int = testRecursion
@inline(never) func testRecursion(_ depth: Int) -> Int {
    var frame = (depth, depth, depth, depth, depth, depth, depth, depth)
    return withUnsafeMutableBytes(of: &frame) { bytes in
        bytes[0] ^= 1
        return depth < 0 ? 0 : testRecursionStep(depth + 1) &+ Int(bytes[1])
    }
}

/// Who ran this command: its parent's PID, with its name where /proc has it.
func requester() -> String {
    let parent = getppid()
    #if os(Linux)
    if let name = try? String(contentsOfFile: "/proc/\(parent)/comm", encoding: .utf8) { return "pid \(parent) (\(name.trimmingCharacters(in: .whitespacesAndNewlines)))" }
    #endif
    return "pid \(parent)"
}

/// This executable's path, to start `supervise` or `serve` from `connect` and `ensure-running`.
func executablePath() -> String {
    #if os(Linux)
    // After an update renamed a new file into place, the link ends in " (deleted)".
    if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
        return path.hasSuffix(" (deleted)") ? String(path.dropLast(" (deleted)".count)) : path
    }
    #endif
    return Bundle.main.executablePath ?? CommandLine.arguments[0]
}

/// `YMUXD_NO_SUPERVISOR=1` makes `connect` and `ensure-running` start `serve` itself, as before #429.
let supervised = ["", "0"].contains(ProcessInfo.processInfo.environment["YMUXD_NO_SUPERVISOR"] ?? "")

/// Starts the server unless the socket answers, and waits for it to: through the supervisor,
/// which it starts, or wakes when it's waiting to restart a server that ended.
func ensureServer(_ paths: Paths, command: String, wait: TimeInterval = 30) throws -> (fd: Int32, started: Bool) {
    if let fd = try? HostSocket.dial(paths.socket) { return (fd, false) }
    try paths.prepare()
    /// Nothing while a server is starting: one holds the lock but hasn't opened its socket yet.
    func start() throws {
        guard paths.runningPID == nil else { return }
        if !supervised {
            let pid = try ServerNode.spawnDetached(executablePath(), arguments: ["serve"], log: paths.log)
            record(paths, "\(command): started serve (pid \(pid)) without a supervisor (YMUXD_NO_SUPERVISOR)")
        } else if let supervisor = paths.supervisorPID {
            kill(supervisor, SIGUSR1)
            record(paths, "\(command): serve isn't running; asked the supervisor (pid \(supervisor)) to start it now")
        } else {
            let pid = try ServerNode.spawnDetached(executablePath(), arguments: ["supervise"], log: paths.log)
            record(paths, "\(command): serve isn't running; started a supervisor (pid \(pid))")
        }
    }
    try start()
    let deadline = Date().addingTimeInterval(wait)
    var checked = Date()
    while Date() < deadline {
        if let fd = try? HostSocket.dial(paths.socket) { return (fd, true) }
        // A supervisor that was just ending (its server had stopped cleanly) ignores the wake-up: start another.
        if supervised, Date().timeIntervalSince(checked) > 2 {
            checked = Date()
            if paths.runningPID == nil, paths.supervisorPID == nil { try start() }
        }
        usleep(100_000)
    }
    throw YmuxError.message("ymuxd didn't start within \(Int(wait)) seconds; see \(paths.log)")
}

// MARK: serve

func hostConfigFile(_ name: String) -> URL {
    let configHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory() + "/.config"
    return URL(fileURLWithPath: configHome).appendingPathComponent("ymux").appendingPathComponent(name)
}

func codexClientIdentity() -> CodexClientIdentity {
    let file = hostConfigFile("codex-client-identity.json")
    do {
        let value = try JSONDecoder().decode(String.self, from: Data(contentsOf: file))
        if value == "ymux" { return .ymux }
        if let name = CodexClientIdentity.validCustomName(value) { return .custom(name) }
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return .codexDefault
    } catch {}
    log("Ignoring \(file.path): expected \"ymux\" or a custom Codex client name (1–64 letters, digits, dots, underscores or hyphens)")
    return .codexDefault
}

func repositoryFolderOverrides() -> [String]? {
    let file = hostConfigFile("repository-folders.json")
    do {
        let folders = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        guard folders.allSatisfy({ ($0.hasPrefix("/") || $0.hasPrefix("~/")) && !$0.contains("\0") }) else {
            log("Ignoring \(file.path): use absolute paths or paths beginning with ~/")
            return nil
        }
        return folders
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return nil
    } catch {
        log("Ignoring \(file.path): expected a JSON array of repository folders")
        return nil
    }
}

@MainActor final class Server {
    let paths: Paths
    let coordinator: Coordinator
    let backend: PTYTerminalBackend
    let service: HostService
    var socket: HostSocket?
    var signals: [DispatchSourceSignal] = []
    var stopping = false
    var lockFD: Int32 = -1
    let began = Date()
    /// The supervisor that started this server, if one did (`YMUXD_SUPERVISOR`).
    var supervisor: pid_t?

    init(paths: Paths) throws {
        self.paths = paths
        try FileManager.default.createDirectory(at: paths.projects, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let c = try Coordinator(directory: paths.state, ymuxVersion: BuildInfo.version)
        coordinator = c
        // Single-file installation. agy's children re-enter the helper below
        // without opening the host database or starting the supervisor.
        c.agyHelper = URL(fileURLWithPath: executablePath())
        // Its goal pages are on a Mac, which may be too old to have the buttons (#477).
        Coordinator.offersDeniedCalls = c.state.settings.clientAllowsDeniedCalls == true
        c.state.settings.codexClientIdentity = codexClientIdentity()
        c.moveRepositoryFolderOverrides = repositoryFolderOverrides()
        // The server's own catalog: projects under its data directory, unless the owner chose another folder there.
        if ProjectCatalog.folderProblem(rootPath: c.state.settings.projectRoot) != nil {
            c.state.settings.projectRoot = paths.projects.path
        }
        backend = PTYTerminalBackend(model: c)
        c.terminals = backend
        c.trustsManagedFolders = true
        // A server takes goals the Mac moves to it as they are (#307).
        c.trustsMovedGoals = true
        // Its leads can ask the Mac to do a step with a local agent, which the user approves there (#313).
        c.offersLocalTasks = true
        let hostName = ProcessInfo.processInfo.environment["YMUXD_HOST_NAME"].flatMap { $0.isEmpty ? nil : $0 } ?? ProcessInfo.processInfo.hostName
        Coordinator.nodePreamble = ServerNode.preamble(hostName: hostName, projectsFolder: c.state.settings.projectRoot)
        service = HostService(model: c, hostName: hostName, ymuxVersion: BuildInfo.version)
        service.acceptsMoves = true
        service.allowsDeniedCalls = true
    }

    func start() throws {
        let c = coordinator
        c.discoverProjects()
        if c.state.settings.metaProject.isEmpty {
            let home = try c.createHomeProject()
            c.state.settings.metaProject = home.id
            log("created the home project \(home.path)")
        }
        try c.persist("settings.ymuxd")
        try perfFixture(c)
        c.startMaintenance()
        let socket = try HostSocket(path: paths.socket)
        let service = self.service
        let user = UserAccount.current()?.name ?? "uid \(getuid())"
        socket.start { fd, ancestry in
            let connection = StreamHostConnection(input: fd, output: fd)
            Task { @MainActor in
                // When the client goes, close this end too, so `ymuxd connect` exits.
                await service.serve(connection, caller: .atSocket(ancestry, codexHost: c.host.record?.pid, identity: user)).value
                connection.close()
            }
        }
        self.socket = socket
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.shutdown(signal: number) } }
            source.resume()
            signals.append(source)
        }
        log("serving \(BuildInfo.version) (\(BuildInfo.commit)) at \(paths.socket); projects \(c.state.settings.projectRoot); "
            + (supervisor.map { "supervised by pid \($0)" } ?? "not supervised: nothing restarts it if it ends"))
        startHeartbeat()
    }

    /// Every minute (`YMUXD_HEARTBEAT_SECONDS`) the time goes to `ymuxd.heartbeat`, and every hour a
    /// line to the log, so that the log and that file say when a server that left no line ended
    /// (#429). It runs on the main actor, so a stale file with a live process means a stuck one.
    func startHeartbeat() {
        let seconds = ProcessInfo.processInfo.environment["YMUXD_HEARTBEAT_SECONDS"].flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil } ?? 60
        let perLogLine = max(1, Int((3600 / seconds).rounded()))
        Task { @MainActor [weak self] in
            var beats = 0
            while let self, !self.stopping {
                self.beat(logging: beats % perLogLine == 0 && beats > 0)
                beats += 1
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }
    private func beat(logging: Bool) {
        let up = ServerUptime.text(Date().timeIntervalSince(began))
        let line = "\(ISO8601DateFormatter().string(from: Date())) pid \(getpid()) up \(up)\n"
        try? line.write(toFile: paths.heartbeat, atomically: true, encoding: .utf8)
        guard logging else { return }
        let terminals = coordinator.state.sessions.filter { backend.process($0.id).map { !$0.hasExited } ?? false }.count
        log("alive: up \(up), \(terminals) agent terminal(s) running, \(coordinator.state.goals?.count ?? 0) goal(s)")
    }

    /// For the Mac's perf probe only (`YMUX_PERF_REMOTE`): `YMUXD_PERF_FIXTURE=entries,agents,goals`
    /// fills an empty server with the perf fixture and turns its agents' services off, and
    /// `YMUXD_PERF_STREAM=1` changes it in memory all the time (an agent's activity every
    /// quarter second, a post every half), so the Mac measures a streaming remote host with
    /// the server's work in its own process.
    private func perfFixture(_ c: Coordinator) throws {
        let env = ProcessInfo.processInfo.environment
        guard let spec = env["YMUXD_PERF_FIXTURE"]?.split(separator: ",").compactMap({ Int($0) }), spec.count == 3 else { return }
        c.state.settings.executable = paths.data.appendingPathComponent("no-codex").path
        c.state.settings.claudeExecutable = paths.data.appendingPathComponent("no-claude").path
        if (c.state.goals ?? []).count < 2 {
            let project = paths.projects.appendingPathComponent("perf")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            c.discoverProjects()
            _ = try PerfFixture.populate(c, project: project, entries: spec[0], agents: spec[1], goals: spec[2])
            try c.persist("perf.fixture")
        }
        // A terminal that streams output (the perf probe's remote terminal), on the
        // agent named "Perf terminal": YMUXD_PERF_TERMINAL is its shell script.
        if let script = env["YMUXD_PERF_TERMINAL"], let i = c.state.sessions.firstIndex(where: { !$0.manager }) ?? c.state.sessions.indices.first {
            c.state.sessions[i].title = "Perf terminal"
            let session = c.state.sessions[i], backend = self.backend
            log("perf terminal: session \(session.id)")
            Task { @MainActor in
                try? await backend.launch(session, plan: { LaunchPlan(arguments: ["/bin/sh", "-c", script], workingDirectory: NSHomeDirectory(), environment: ProcessInfo.processInfo.environment) })
            }
        }
        guard env["YMUXD_PERF_STREAM"] != nil, let goal = (c.state.goals ?? []).max(by: { ($0.ledgerEntries?.count ?? 0) < ($1.ledgerEntries?.count ?? 0) }),
              let session = c.state.sessions.first(where: { $0.goalID == goal.id }) ?? c.state.sessions.first else { return }
        log("perf stream: goal \(goal.id), session \(session.id)")
        Task { @MainActor in
            var n = 0
            while true {
                if let i = c.state.sessions.firstIndex(where: { $0.id == session.id }) { c.state.sessions[i].activity = c.state.sessions[i].activity == "Running" ? "Idle" : "Running" }
                if n % 2 == 0, let g = c.state.goals?.firstIndex(where: { $0.id == goal.id }) {
                    var current = c.state.goals![g]
                    current.ledgerEntries = (current.ledgerEntries ?? []) + [GoalLedgerEntry(author: "Lead agent", authorID: current.managerID, kind: "message", body: "Remote post \(n / 2)")]
                    current.unseenUpdateAt = current.unseenUpdateAt ?? Date(); current.revision += 1; current.updatedAt = Date()
                    c.state.goals![g] = current
                }
                n += 1
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// The Mac app's quit, without its questions: agents stop (Codex turns are
    /// interrupted; terminals get SIGHUP and SIGTERM, then SIGKILL after their grace),
    /// everything is saved, and the next start restores and resumes them.
    func shutdown(signal number: Int32) {
        guard !stopping else { return }
        stopping = true
        log("signal \(number) (\(ServerExit.signalName(number))): stopping")
        socket?.stop()
        let c = coordinator, backend = self.backend, service = self.service, paths = self.paths
        c.stopMaintenance()
        Task { @MainActor in
            await c.shutdownForServer(stopTerminals: {
                let processes = c.state.sessions.compactMap { backend.process($0.id) }
                backend.stopAll()
                let deadline = Date().addingTimeInterval(5)
                while processes.contains(where: { !$0.hasExited }), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
                let left = processes.filter { !$0.hasExited }.count
                if left > 0 { log("\(left) terminal process(es) still running after SIGKILL") }
            }, log: log)
            await service.flush()
            unlink(paths.pid)
            unlink(paths.heartbeat)
            quit(0, "stopped")
        }
    }
}

@MainActor var running: Server?

/// Every way `serve` ends is logged with its reason (#429): exit status 0 only after a stop
/// (SIGTERM, SIGINT or SIGHUP), 3 when another server holds the lock, 1 when it can't start,
/// 70 if the main run loop ever returned. What it can't log (SIGKILL, a crash) its supervisor does.
func serve(_ paths: Paths) -> Never {
    logUnexpectedExits()
    installCrashLog()
    let supervisor = ProcessInfo.processInfo.environment["YMUXD_SUPERVISOR"].flatMap { pid_t($0) }
    unsetenv("YMUXD_SUPERVISOR")  // not for its agents
    do { try paths.prepare() } catch { quit(1, "can't start: \(error.localizedDescription)") }
    // One server per data directory; the lock goes when the process does.
    let lockFD = open(paths.lock, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lockFD >= 0 else { quit(1, "can't start: can't open \(paths.lock): \(String(cString: strerror(errno)))") }
    // A moment's grace: a `status` or `connect` probing the lock, or a server that's just exiting.
    var locked = flock(lockFD, LOCK_EX | LOCK_NB) == 0
    for _ in 0..<10 where !locked { usleep(100_000); locked = flock(lockFD, LOCK_EX | LOCK_NB) == 0 }
    guard locked else { quit(ServerSupervisor.anotherServerStatus, "not starting: ymuxd is already running for \(paths.data.path)" + (paths.runningPID.map { " (pid \($0))" } ?? "")) }
    try? "\(getpid())\n".write(toFile: paths.pid, atomically: true, encoding: .utf8)
    Task { @MainActor in
        do {
            let server = try Server(paths: paths)
            server.lockFD = lockFD
            server.supervisor = supervisor
            try server.start()
            running = server
            scheduleTestCrash()
        } catch {
            unlink(paths.pid)
            quit(1, "can't start: \(error.localizedDescription)")
        }
    }
    RunLoop.main.run()
    quit(70, "exiting: the main run loop returned, which it shouldn't")
}

// MARK: supervise

/// Runs `serve` as its child and restarts it when it ends by itself (`ServerSupervisor`, #429).
/// One per data directory: it holds an `fcntl` lock on `ymuxd-supervisor.lock`, which also tells
/// `connect`, `stop` and `status` its PID. A second one asks the first to start `serve` now.
func supervise(_ paths: Paths) -> Never {
    logUnexpectedExits()
    installCrashLog()
    do { try paths.prepare() } catch { quit(1, "supervisor: can't start: \(error.localizedDescription)") }
    let lockFD = open(paths.supervisorLock, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lockFD >= 0 else { quit(1, "supervisor: can't open \(paths.supervisorLock): \(String(cString: strerror(errno)))") }
    var lock = wholeFileLock()
    guard fcntl(lockFD, F_SETLK, &lock) == 0 else {
        // Asking about the lock from here is safe: this process doesn't hold it.
        let other = paths.supervisorPID
        if let other { kill(other, SIGUSR1) }
        quit(0, "supervisor: another supervisor" + (other.map { " (pid \($0))" } ?? "") + " is running; asked it to start serve now")
    }
    // The running file, under its own name: a renamed-in update doesn't change what a restart runs.
    #if os(Linux)
    let program = "/proc/self/exe"
    #else
    let program = executablePath()
    #endif
    let name = executablePath()
    let supervisor = ServerSupervisor(policy: .from(environment: ProcessInfo.processInfo.environment), log: log) {
        try ServerNode.spawnDetached(program, arguments: ["serve"], log: paths.log, argv0: name, environment: ["YMUXD_SUPERVISOR": "\(getpid())"])
    }
    let queue = DispatchQueue(label: "ymuxd.supervisor.signals")
    var sources: [DispatchSourceSignal] = []
    for number in [SIGTERM, SIGINT, SIGHUP, SIGUSR1] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler {
            if number == SIGUSR1 { supervisor.restartNow() }
            else { log("supervisor: signal \(number) (\(ServerExit.signalName(number)))"); supervisor.stop() }
        }
        source.resume()
        sources.append(source)
    }
    log("supervisor \(BuildInfo.version) (\(BuildInfo.commit)) for \(paths.data.path)")
    let code = supervisor.run()
    withExtendedLifetime(sources) {}
    quit(code, code == 0 ? "supervisor: stopped" : "supervisor: stopped without a server")
}

// MARK: client commands

func connect(_ paths: Paths) -> Never {
    let fd: Int32
    do { fd = try ensureServer(paths, command: "connect").fd } catch { fail(error.localizedDescription) }
    HostSocket.bridge(socket: fd, input: 0, output: 1)
    exit(0)
}

func ensureRunning(_ paths: Paths) -> Never {
    do {
        let (fd, started) = try ensureServer(paths, command: "ensure-running")
        _ = close(fd)
        let pid = paths.runningPID.map(String.init) ?? "?"
        print(started ? "ymuxd started (pid \(pid))" : "ymuxd is running (pid \(pid))")
        exit(0)
    } catch { fail(error.localizedDescription) }
}

final class Lines: @unchecked Sendable { var values: [String] = [] }

/// The supervisor and the last heartbeat, for `status`.
func supervisionLines(_ paths: Paths) -> [String] {
    var lines = [paths.supervisorPID.map { "supervisor: pid \($0)" } ?? "supervisor: none; it starts again with the next connect or ensure-running"]
    if let text = try? String(contentsOfFile: paths.heartbeat, encoding: .utf8), let modified = (try? FileManager.default.attributesOfItem(atPath: paths.heartbeat))?[.modificationDate] as? Date {
        lines.append("last heartbeat: \(ServerUptime.text(Date().timeIntervalSince(modified))) ago (\(text.trimmingCharacters(in: .whitespacesAndNewlines)))")
    }
    return lines
}

func status(_ paths: Paths) -> Never {
    guard let fd = try? HostSocket.dial(paths.socket) else {
        print("ymuxd isn't running (data \(paths.data.path))")
        supervisionLines(paths).forEach { print($0) }
        exit(3)
    }
    let connection = StreamHostConnection(input: fd, output: fd)
    let done = DispatchSemaphore(value: 0)
    let lines = Lines()
    Task {
        let client = HostClient()
        do {
            try await client.connect(connection, client: "ymuxd status")
            let snapshot = await client.snapshot()
            if let hello = snapshot.hello { lines.values.append("host \(hello.hostName), ymux \(hello.ymuxVersion), protocol \(hello.protocol)") }
            lines.values.append("goals: \(snapshot.goals.count), projects: \(snapshot.projects.count)")
        } catch { lines.values.append("the host didn't answer: \(error.localizedDescription)") }
        await client.disconnect()
        done.signal()
    }
    _ = done.wait(timeout: .now() + 15)
    print("ymuxd is running (pid \(paths.runningPID.map(String.init) ?? "?"), data \(paths.data.path))")
    lines.values.forEach { print($0) }
    supervisionLines(paths).forEach { print($0) }
    exit(0)
}

/// SIGTERM to the supervisor, which passes it on to the server and doesn't restart it, and to
/// the server itself, in case it has no supervisor (it ignores the second one); then waits for both.
func stop(_ paths: Paths) -> Never {
    let supervisor = paths.supervisorPID, server = paths.runningPID
    guard supervisor != nil || server != nil else { print("ymuxd isn't running"); exit(0) }
    let what = [server.map { "serve (pid \($0))" }, supervisor.map { "its supervisor (pid \($0))" }].compactMap { $0 }.joined(separator: " and ")
    record(paths, "stop: \(requester()) asked to stop \(what)")
    if let supervisor { kill(supervisor, SIGTERM) }
    if let server { kill(server, SIGTERM) }
    let deadline = Date().addingTimeInterval(30)
    func running() -> Bool { (server.map { kill($0, 0) == 0 } ?? false) || paths.supervisorPID != nil }
    while running(), Date() < deadline { usleep(100_000) }
    guard !running() else { fail("ymuxd (\(what)) is still running after 30 seconds") }
    print("ymuxd stopped")
    exit(0)
}

let paths = Paths.resolve()
switch CommandLine.arguments.dropFirst().first {
case "hook", "mcp", "agy-status":
    let operation = CommandLine.arguments[1]
    Task {
        try? await runAgyHelper(operation)
        exit(0)
    }
    dispatchMain()
case "serve": serve(paths)
case "supervise": supervise(paths)
case "connect": connect(paths)
case "ensure-running": ensureRunning(paths)
case "status": status(paths)
case "stop": stop(paths)
case "update-agents": exit(AgentUpdater.run(stateDirectory: paths.state) { print($0); fflush(stdout) })
case "version", "--version": print("ymuxd \(BuildInfo.version) (\(BuildInfo.commit))")
default: fail(usage, code: 2)
}
