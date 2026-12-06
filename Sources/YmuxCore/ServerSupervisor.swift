import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// How a server process ended, from its wait status: an exit status, or the signal that
/// ended it. A SIGKILL or a crash leaves nothing in the server's own log, so the process
/// that waits for it (`ServerSupervisor`) is the only one that can say which it was (#429).
public enum ServerExit: Equatable, Sendable, CustomStringConvertible {
    case exited(Int32)
    case signaled(Int32, coreDumped: Bool)

    public init(waitStatus status: Int32) {
        let signal = status & 0x7F
        if signal == 0 { self = .exited((status >> 8) & 0xFF) }
        else { self = .signaled(signal, coreDumped: status & 0x80 != 0) }
    }

    public var description: String {
        switch self {
        case .exited(let code): return "exited with status \(code)"
        case .signaled(let number, let core): return "was killed by signal \(number) (\(Self.signalName(number)))" + (core ? ", core dumped" : "")
        }
    }

    /// SIGKILL, SIGSEGV and so on; the numbers differ between Linux and macOS.
    public static func signalName(_ number: Int32) -> String {
        var names: [(Int32, String)] = [(SIGHUP, "SIGHUP"), (SIGINT, "SIGINT"), (SIGQUIT, "SIGQUIT"), (SIGILL, "SIGILL"), (SIGTRAP, "SIGTRAP"),
                                        (SIGABRT, "SIGABRT"), (SIGBUS, "SIGBUS"), (SIGFPE, "SIGFPE"), (SIGKILL, "SIGKILL"), (SIGUSR1, "SIGUSR1"),
                                        (SIGSEGV, "SIGSEGV"), (SIGUSR2, "SIGUSR2"), (SIGPIPE, "SIGPIPE"), (SIGALRM, "SIGALRM"), (SIGTERM, "SIGTERM"),
                                        (SIGXCPU, "SIGXCPU"), (SIGXFSZ, "SIGXFSZ"), (SIGVTALRM, "SIGVTALRM"), (SIGPROF, "SIGPROF"), (SIGSYS, "SIGSYS")]
        #if os(Linux)
        names += [(SIGPWR, "SIGPWR"), (SIGSTKFLT, "SIGSTKFLT")]
        #endif
        return names.first { $0.0 == number }?.1 ?? "SIG\(number)"
    }
}

/// When `ServerSupervisor` restarts a server that ended by itself, and when it stops trying.
public struct SupervisorPolicy: Equatable, Sendable {
    /// The wait before the first restart; each quick failure in a row doubles it.
    public var firstDelay: TimeInterval
    /// The longest wait between restarts.
    public var maximumDelay: TimeInterval
    /// A run at least this long isn't a quick failure: the count starts again.
    public var stableRun: TimeInterval
    /// After this many quick failures in a row the supervisor gives up.
    public var maximumQuickFailures: Int

    public init(firstDelay: TimeInterval = 1, maximumDelay: TimeInterval = 300, stableRun: TimeInterval = 600, maximumQuickFailures: Int = 10) {
        self.firstDelay = firstDelay; self.maximumDelay = maximumDelay; self.stableRun = stableRun; self.maximumQuickFailures = maximumQuickFailures
    }

    /// The default, with `YMUXD_RESTART_DELAY`, `YMUXD_RESTART_MAX_DELAY`, `YMUXD_STABLE_RUN` (seconds)
    /// and `YMUXD_RESTART_LIMIT` (failures) from `environment` where they're given, for tests.
    public static func from(environment: [String: String]) -> SupervisorPolicy {
        var policy = SupervisorPolicy()
        if let value = environment["YMUXD_RESTART_DELAY"].flatMap(TimeInterval.init), value >= 0 { policy.firstDelay = value }
        if let value = environment["YMUXD_RESTART_MAX_DELAY"].flatMap(TimeInterval.init), value >= 0 { policy.maximumDelay = value }
        if let value = environment["YMUXD_STABLE_RUN"].flatMap(TimeInterval.init), value >= 0 { policy.stableRun = value }
        if let value = environment["YMUXD_RESTART_LIMIT"].flatMap(Int.init), value > 0 { policy.maximumQuickFailures = value }
        return policy
    }

    /// The wait before restarting after `failures` quick failures in a row (from 1), or nil to give up.
    public func delay(afterQuickFailures failures: Int) -> TimeInterval? {
        guard failures < maximumQuickFailures else { return nil }
        let doubled = firstDelay * pow(2, Double(max(0, failures - 1)))
        return min(maximumDelay, doubled)
    }
}

/// Keeps `ymuxd serve` running without the Mac (#429): `ymuxd connect` and `ensure-running` start
/// `ymuxd supervise` in a session of its own, which starts `serve` as its child, waits for it, logs
/// how it ended (exit status or signal) and starts it again after a crash, with a growing wait and
/// a limit (`SupervisorPolicy`). It doesn't restart a server that stopped cleanly (exit status 0,
/// after a SIGTERM to the server alone), one that found another server running (status 3), or any
/// server once it was asked to stop (`stop`, on SIGTERM to the supervisor), which it passes on to the
/// server as SIGTERM before waiting for it. `restartNow` (SIGUSR1, from a `connect` that found no
/// server) skips the current wait. docs/ymuxd.md, "Supervisor".
public final class ServerSupervisor: @unchecked Sendable {
    /// Exit status of a server that found another one holding the data directory's lock.
    public static let anotherServerStatus: Int32 = 3

    public let policy: SupervisorPolicy
    private let spawn: () throws -> pid_t
    private let log: (String) -> Void
    private let condition = NSCondition()
    private var child: pid_t?
    private var stopping = false
    private var wakeEarly = false
    /// The servers it started, in order; for tests and the log.
    public private(set) var started: [pid_t] = []

    public init(policy: SupervisorPolicy = SupervisorPolicy(), log: @escaping (String) -> Void, spawn: @escaping () throws -> pid_t) {
        self.policy = policy; self.log = log; self.spawn = spawn
    }

    /// Stops supervising: SIGTERM to the running server, and no restart after it ends. Any thread.
    public func stop() {
        condition.lock(); defer { condition.unlock() }
        guard !stopping else { return }
        stopping = true
        if let child {
            log("supervisor: stopping; passing SIGTERM on to serve (pid \(child))")
            kill(child, SIGTERM)
        } else {
            log("supervisor: stopping")
        }
        condition.broadcast()
    }

    /// Ends the wait before a restart now. Any thread.
    public func restartNow() {
        condition.lock(); defer { condition.unlock() }
        guard child == nil, !stopping else { return }
        wakeEarly = true
        condition.broadcast()
    }

    /// The server running now, if any.
    public var serverPID: pid_t? { condition.lock(); defer { condition.unlock() }; return child }

    /// Runs until asked to stop, the server stops by itself, or it gives up. Returns the
    /// supervisor's exit status: 0 for a stop, 1 when it gave up or couldn't start the server.
    public func run() -> Int32 {
        var quickFailures = 0
        while true {
            condition.lock()
            if stopping { condition.unlock(); return 0 }
            let pid: pid_t
            do { pid = try spawn() } catch {
                condition.unlock()
                log("supervisor: can't start serve: \(error.localizedDescription)")
                quickFailures += 1
                guard wait(after: quickFailures) else { return stoppingNow ? 0 : 1 }
                continue
            }
            child = pid; started.append(pid)
            condition.unlock()
            log("supervisor: started serve (pid \(pid))")
            let began = Date()
            let exit = waitForExit(pid)
            let ran = Date().timeIntervalSince(began)
            let stopRequested = stoppingNow
            let summary = "supervisor: serve (pid \(pid)) \(exit) after \(ServerUptime.text(ran))"
            if stopRequested { log(summary + "; not restarting, as asked"); return 0 }
            switch exit {
            case .exited(0):
                log(summary + ": it stopped cleanly, so the supervisor stops too"); return 0
            case .exited(Self.anotherServerStatus):
                log(summary + ": another server holds the data directory, so the supervisor stops"); return 0
            default:
                quickFailures = ran >= policy.stableRun ? 1 : quickFailures + 1
                guard let delay = policy.delay(afterQuickFailures: quickFailures) else {
                    log(summary + "; giving up after \(quickFailures) quick failures in a row. The next `ymuxd connect` or `ymuxd ensure-running` starts it again.")
                    return 1
                }
                log(summary + "; restarting in \(ServerUptime.text(delay))" + (quickFailures > 1 ? " (\(quickFailures) quick failures in a row)" : ""))
                guard sleep(delay) else { log("supervisor: not restarting, as asked"); return 0 }
            }
        }
    }

    private var stoppingNow: Bool { condition.lock(); defer { condition.unlock() }; return stopping }

    /// Waits as the policy says after a spawn failure; false to stop.
    private func wait(after failures: Int) -> Bool {
        guard let delay = policy.delay(afterQuickFailures: failures) else {
            log("supervisor: giving up after \(failures) failures in a row")
            return false
        }
        return sleep(delay)
    }

    /// Waits `seconds` or until `restartNow`; false if asked to stop meanwhile.
    private func sleep(_ seconds: TimeInterval) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(seconds)
        while !stopping, !wakeEarly, Date() < deadline { _ = condition.wait(until: deadline) }
        if wakeEarly, !stopping { log("supervisor: restarting now, as asked") }
        wakeEarly = false
        return !stopping
    }

    /// Waits for `pid` to end without reaping it first, so that `stop` never signals a reaped
    /// (and maybe reused) PID: the child is cleared under the lock before it's reaped.
    private func waitForExit(_ pid: pid_t) -> ServerExit {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        condition.lock(); child = nil; condition.unlock()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return ServerExit(waitStatus: status)
    }

}

/// A duration for ymuxd's log: "4.2 s", "95 s", "12 min 5 s", "3 h 7 min".
public enum ServerUptime {
    public static func text(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1f s", seconds) }
        let total = Int(seconds.rounded())
        if total < 120 { return "\(total) s" }
        let hours = total / 3600, minutes = (total % 3600) / 60
        return hours > 0 ? "\(hours) h \(minutes) min" : "\(minutes) min \(total % 60) s"
    }
}
