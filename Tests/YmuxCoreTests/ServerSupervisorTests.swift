import XCTest
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// ymuxd's supervisor (#429): it records how `serve` ended, restarts it after a crash or a
/// SIGKILL with a growing wait and a limit, and leaves a server alone that stopped cleanly or
/// that it was asked to stop. The servers here are small shell scripts started the way the
/// supervisor starts `serve` (`ServerNode.spawnDetached`).
final class ServerSupervisorTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("sup-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    /// A supervisor whose server is `script`; each run's PID is appended to `pids`.
    private func supervisor(_ script: String, policy: SupervisorPolicy = SupervisorPolicy(firstDelay: 0.05), lines: Lines) -> ServerSupervisor {
        let log = directory.appendingPathComponent("server.log").path
        let pids = directory.appendingPathComponent("pids").path
        let run = directory.appendingPathComponent("run").path
        return ServerSupervisor(policy: policy, log: { lines.append($0) }) {
            try ServerNode.spawnDetached("/bin/sh", arguments: ["-c", "echo $$ >> '\(pids)'; n=$(wc -l < '\(pids)' | tr -d ' '); RUN=\(run) N=$n; " + script], log: log)
        }
    }
    private func pids() -> [pid_t] {
        ((try? String(contentsOf: directory.appendingPathComponent("pids"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }
    private func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { usleep(20_000) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }
    /// Runs the supervisor on a thread of its own; the result arrives in `done`.
    private func start(_ supervisor: ServerSupervisor) -> (XCTestExpectation, Box) {
        let finished = expectation(description: "supervisor returned"), box = Box()
        Thread.detachNewThread { box.code = supervisor.run(); finished.fulfill() }
        return (finished, box)
    }
    final class Box: @unchecked Sendable { var code: Int32 = -1 }

    func testASIGKILLedServerIsRecordedAndRestartedAndAStopEndsItForGood() throws {
        let lines = Lines()
        // Each run waits until it's stopped; on SIGTERM it records that and exits 0, as serve does.
        // It marks itself ready once the trap is set, so a stop under load can't arrive before it.
        let supervisor = supervisor("trap 'echo term-$N >> $RUN; exit 0' TERM; touch $RUN.ready$N; while :; do sleep 0.05; done", lines: lines)
        let (finished, box) = start(supervisor)
        waitFor("the first server") { pids().count == 1 && supervisor.serverPID == pids()[0] }
        let first = pids()[0]
        XCTAssertEqual(getsid(first), first, "The server runs in a session of its own")
        kill(first, SIGKILL)
        waitFor("a second server") { pids().count == 2 && supervisor.serverPID == pids()[1] }
        waitFor("the second server's trap") { FileManager.default.fileExists(atPath: directory.appendingPathComponent("run.ready2").path) }
        XCTAssertTrue(lines.values.contains { $0.contains("serve (pid \(first)) was killed by signal \(SIGKILL) (SIGKILL)") && $0.contains("restarting in") }, "\(lines.values)")

        supervisor.stop()
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(box.code, 0)
        XCTAssertEqual(pids().count, 2, "No server is started after a stop")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("run"), encoding: .utf8), "term-2\n", "The stop reached the running server as SIGTERM")
        XCTAssertTrue(lines.values.contains { $0.contains("passing SIGTERM on to serve (pid \(pids()[1]))") }, "\(lines.values)")
        XCTAssertTrue(lines.values.last?.contains("exited with status 0") == true && lines.values.last?.contains("not restarting, as asked") == true, "\(lines.values)")
    }

    func testACrashIsRecordedWithItsSignal() throws {
        let lines = Lines()
        // The first run crashes as a stack overflow would; the second stays until stopped.
        let supervisor = supervisor("if [ $N = 1 ]; then kill -SEGV $$; fi; trap 'exit 0' TERM; while :; do sleep 0.05; done", lines: lines)
        let (finished, _) = start(supervisor)
        waitFor("a restart after the crash") { pids().count == 2 && supervisor.serverPID == pids()[1] }
        XCTAssertTrue(lines.values.contains { $0.contains("was killed by signal \(SIGSEGV) (SIGSEGV)") }, "\(lines.values)")
        supervisor.stop()
        wait(for: [finished], timeout: 10)
    }

    func testAServerThatStoppedCleanlyIsNotRestarted() throws {
        let lines = Lines()
        let supervisor = supervisor("exit 0", lines: lines)
        let (finished, box) = start(supervisor)
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(box.code, 0)
        XCTAssertEqual(pids().count, 1)
        XCTAssertTrue(lines.values.last?.contains("exited with status 0") == true && lines.values.last?.contains("stopped cleanly") == true, "\(lines.values)")
    }

    func testAServerThatFoundAnotherRunningIsNotRestarted() throws {
        let lines = Lines()
        let supervisor = supervisor("exit \(ServerSupervisor.anotherServerStatus)", lines: lines)
        let (finished, box) = start(supervisor)
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(box.code, 0)
        XCTAssertEqual(pids().count, 1, "Two servers can't share a data directory, so trying again would only loop")
        XCTAssertTrue(lines.values.last?.contains("another server holds the data directory") == true, "\(lines.values)")
    }

    func testACrashLoopBacksOffAndGivesUp() throws {
        let lines = Lines()
        let policy = SupervisorPolicy(firstDelay: 0.1, maximumDelay: 0.3, stableRun: 60, maximumQuickFailures: 4)
        let supervisor = supervisor("exit 1", policy: policy, lines: lines)
        let began = Date()
        let (finished, box) = start(supervisor)
        wait(for: [finished], timeout: 20)
        let elapsed = Date().timeIntervalSince(began)
        XCTAssertEqual(box.code, 1)
        XCTAssertEqual(pids().count, 4, "Started once and restarted after each of the first three failures")
        // 0.1 + 0.2 + 0.3 (capped) between the four runs.
        XCTAssertGreaterThanOrEqual(elapsed, 0.6)
        let waits = lines.values.compactMap { line in line.range(of: "restarting in ").map { String(line[$0.upperBound...].prefix(5)) } }
        XCTAssertEqual(waits, ["0.1 s", "0.2 s", "0.3 s"], "Doubling up to the maximum: \(lines.values)")
        XCTAssertTrue(lines.values.last?.contains("exited with status 1") == true && lines.values.last?.contains("giving up after 4 quick failures") == true, "\(lines.values)")
    }

    func testALongRunStartsTheCountAgain() throws {
        let lines = Lines()
        // Runs 1 and 2 fail at once, run 3 runs past `stableRun` and then fails, run 4 stays.
        let policy = SupervisorPolicy(firstDelay: 0.05, maximumDelay: 10, stableRun: 0.6, maximumQuickFailures: 3)
        let supervisor = supervisor("case $N in 1|2) exit 1;; 3) sleep 0.8; exit 1;; esac; trap 'exit 0' TERM; while :; do sleep 0.05; done", policy: policy, lines: lines)
        let (finished, _) = start(supervisor)
        waitFor("the fourth server") { pids().count == 4 && supervisor.serverPID == pids()[3] }
        // Without the reset, the third failure in a row would have been the limit.
        let restarts = lines.values.filter { $0.contains("restarting in") }
        XCTAssertEqual(restarts.count, 3, "\(lines.values)")
        XCTAssertTrue(restarts[1].contains("2 quick failures in a row"), "\(restarts)")
        XCTAssertFalse(restarts[2].contains("quick failures in a row"), "A run past stableRun counts as the first failure: \(restarts)")
        supervisor.stop()
        wait(for: [finished], timeout: 10)
    }

    func testAStopDuringTheWaitEndsWithoutARestart() throws {
        let lines = Lines()
        let supervisor = supervisor("exit 1", policy: SupervisorPolicy(firstDelay: 30), lines: lines)
        let (finished, box) = start(supervisor)
        waitFor("the wait before a restart") { lines.values.contains { $0.contains("restarting in 30 s") } }
        let began = Date()
        supervisor.stop()
        wait(for: [finished], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        XCTAssertEqual(box.code, 0)
        XCTAssertEqual(pids().count, 1)
    }

    func testRestartNowSkipsTheWait() throws {
        let lines = Lines()
        let supervisor = supervisor("if [ $N = 1 ]; then exit 1; fi; trap 'exit 0' TERM; while :; do sleep 0.05; done", policy: SupervisorPolicy(firstDelay: 30), lines: lines)
        let (finished, _) = start(supervisor)
        waitFor("the wait before a restart") { lines.values.contains { $0.contains("restarting in 30 s") } }
        let began = Date()
        supervisor.restartNow()
        waitFor("the second server", timeout: 5) { pids().count == 2 }
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        XCTAssertTrue(lines.values.contains { $0.contains("restarting now, as asked") }, "\(lines.values)")
        supervisor.stop()
        wait(for: [finished], timeout: 10)
    }

    func testPolicyDelaysAndEnvironment() {
        let policy = SupervisorPolicy(firstDelay: 1, maximumDelay: 300, stableRun: 600, maximumQuickFailures: 10)
        XCTAssertEqual((1...10).map { policy.delay(afterQuickFailures: $0) }, [1, 2, 4, 8, 16, 32, 64, 128, 256, nil])
        XCTAssertEqual(SupervisorPolicy(firstDelay: 100).delay(afterQuickFailures: 3), 300, "Capped at the maximum")
        let fromEnvironment = SupervisorPolicy.from(environment: ["YMUXD_RESTART_DELAY": "0.5", "YMUXD_RESTART_MAX_DELAY": "4", "YMUXD_STABLE_RUN": "30", "YMUXD_RESTART_LIMIT": "3"])
        XCTAssertEqual(fromEnvironment, SupervisorPolicy(firstDelay: 0.5, maximumDelay: 4, stableRun: 30, maximumQuickFailures: 3))
        XCTAssertEqual(SupervisorPolicy.from(environment: ["YMUXD_RESTART_DELAY": "soon"]), SupervisorPolicy())
    }

    func testExitDescriptions() {
        XCTAssertEqual(ServerExit(waitStatus: 0).description, "exited with status 0")
        XCTAssertEqual(ServerExit(waitStatus: 70 << 8).description, "exited with status 70")
        XCTAssertEqual(ServerExit(waitStatus: SIGKILL).description, "was killed by signal \(SIGKILL) (SIGKILL)")
        XCTAssertEqual(ServerExit(waitStatus: SIGSEGV | 0x80).description, "was killed by signal \(SIGSEGV) (SIGSEGV), core dumped")
        XCTAssertEqual(ServerUptime.text(4.25), "4.2 s")
        XCTAssertEqual(ServerUptime.text(725), "12 min 5 s")
        XCTAssertEqual(ServerUptime.text(3 * 3600 + 7 * 60 + 20), "3 h 7 min")
    }
}
