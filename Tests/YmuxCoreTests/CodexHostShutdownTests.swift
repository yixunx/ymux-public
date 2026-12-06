import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import YmuxCore

/// ymuxd's Codex host at shutdown (docs/ymuxd.md, "Signals at shutdown"): stopped by
/// ymuxd itself after the turns are interrupted, with SIGTERM, then SIGHUP and SIGKILL
/// after a grace. A Python script stands in for Codex: it reports its signal mask and
/// ignored signals, and which signal stopped it.
@MainActor final class CodexHostShutdownTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ymux host stop \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func fakeCodex() throws -> URL {
        let script = directory.appendingPathComponent("codex")
        try #"""
        #!/usr/bin/python3
        import os, signal, sys, time
        if sys.argv[1:2] == ['--version']:
            print('codex-fake 1'); sys.exit(0)
        report = os.environ['FAKE_REPORT']
        def write(line):
            with open(report, 'a') as f: f.write(line + '\n')
        blocked = sorted(int(s) for s in signal.pthread_sigmask(signal.SIG_BLOCK, []))
        ignored = [int(s) for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP) if signal.getsignal(s) == signal.SIG_IGN]
        write('start blocked=%s ignored=%s' % (blocked, ignored))
        def on_int(number, frame):
            write('sigint'); os._exit(0)
        def on_term(number, frame):
            write('sigterm'); os._exit(0)
        signal.signal(signal.SIGINT, on_int)
        signal.signal(signal.SIGTERM, signal.SIG_IGN if os.environ.get('FAKE_IGNORE_TERM') else on_term)
        if os.environ.get('FAKE_IGNORE_HUP'): signal.signal(signal.SIGHUP, signal.SIG_IGN)
        while True: time.sleep(0.05)
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
    private var report: URL { directory.appendingPathComponent("report.log") }
    private func lines() -> [String] { ((try? String(contentsOf: report, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    private func waitForLine(_ prefix: String, timeout: TimeInterval = 10) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let line = lines().first(where: { $0.hasPrefix(prefix) }) { return line }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw YmuxError.message("no \(prefix) line in \(lines())")
    }
    private func environment(_ extra: [String: String] = [:]) -> [String: String] {
        ProcessInfo.processInfo.environment.merging(["FAKE_REPORT": report.path].merging(extra) { $1 }) { $1 }
    }

    /// A host that doesn't stop within the grace gets SIGHUP, then SIGKILL.
    func testHostThatIgnoresSIGTERMGetsSIGHUPThenSIGKILL() async throws {
        for (ignoreHangup, expected) in [(false, CodexHost.StopOutcome.hungUp), (true, .killed)] {
            try? FileManager.default.removeItem(at: report)
            let host = try CodexHost(directory: directory)
            try host.launch(executable: try fakeCodex().path, environment: environment(["FAKE_IGNORE_TERM": "1"].merging(ignoreHangup ? ["FAKE_IGNORE_HUP": "1"] : [:]) { $1 }))
            let pid = try XCTUnwrap(host.record?.pid)
            _ = try await waitForLine("start")
            let began = Date()
            let outcome = await host.stop(grace: 0.5, hangupWait: 0.5)
            XCTAssertEqual(outcome, expected)
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), ignoreHangup ? 1 : 0.5)
            XCTAssertLessThan(Date().timeIntervalSince(began), 4)
            XCTAssertNil(host.record)
            XCTAssertNotEqual(kill(pid, 0), 0)
        }
    }

    /// After a crash the next ymuxd finds the host in host.json, checks its command line
    /// is the saved host's, and stops it with SIGTERM and SIGINT (whichever it heeds).
    func testSavedHostFromAnEarlierRunIsStoppedAfterItsCommandLineIsChecked() async throws {
        let first = try CodexHost(directory: directory)
        try first.launch(executable: try fakeCodex().path, environment: environment())
        let pid = try XCTUnwrap(first.record?.pid)
        _ = try await waitForLine("start")
        let next = try CodexHost(directory: directory)
        XCTAssertEqual(next.record?.pid, pid)
        XCTAssertTrue(next.isRunning)
        let outcome = await next.stop(grace: 5)
        XCTAssertEqual(outcome, .exited)
        XCTAssertNotEqual(kill(pid, 0), 0)
        withExtendedLifetime(first) {}
    }

    /// One that isn't the saved host (its command line differs) is left alone.
    func testUnverifiedSavedHostIsNotSignalled() async throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["30"]
        try sleeper.run()
        defer { sleeper.terminate(); sleeper.waitUntilExit() }
        let record = HostRecord(endpoint: "ws://127.0.0.1:1", pid: sleeper.processIdentifier, executable: "/bin/sleep", version: "test", instanceID: "test")
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("host.json"))
        let host = try CodexHost(directory: directory)
        guard case .stillRunning = await host.stop(grace: 0.2) else { return XCTFail("signalled a process it couldn't verify") }
        XCTAssertTrue(sleeper.isRunning)
        XCTAssertNotNil(host.record)
    }

    /// The host starts with nothing blocked or ignored, and SIGTERM stops it.
    func testHostStopsOnSIGTERM() async throws {
        let host = try CodexHost(directory: directory)
        try host.launch(executable: try fakeCodex().path, environment: environment())
        _ = try await waitForLine("start")
        XCTAssertEqual(lines().first, "start blocked=[] ignored=[]")
        let began = Date()
        let outcome = await host.stop(grace: 5)
        XCTAssertEqual(outcome, .exited)
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        XCTAssertFalse(lines().contains { $0.hasPrefix("sigint") }, "SIGTERM, not SIGINT, stopped it")
    }

    /// ymuxd's order: interrupt the turns while the host runs, save, stop the terminals,
    /// and only then stop the host.
    func testServerShutdownInterruptsTurnsBeforeStoppingTheHost() async throws {
        let state = directory.appendingPathComponent("state")
        let c = try Coordinator(directory: state)
        var session = Session(projectID: "fixture", title: "Working lead", workspace: directory.path)
        session.threadID = "thread-1"; session.activeTurn = "turn-1"; session.activity = "Running"
        c.state.sessions = [session]
        try c.host.launch(executable: try fakeCodex().path, environment: environment())
        let pid = try XCTUnwrap(c.host.record?.pid)
        _ = try await waitForLine("start")
        let fixture = try WebSocketFixture(methodLog: report)
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        var logged: [String] = []
        let report = self.report
        await c.shutdownForServer(interruptTimeout: 0.3, hostGrace: 5, stopTerminals: {
            if let handle = try? FileHandle(forWritingTo: report) { handle.seekToEndOfFile(); handle.write(Data("terminals\n".utf8)); handle.closeFile() }
        }, log: { logged.append($0) })
        let order = lines().map { String($0.prefix(while: { $0 != " " })) }.filter { ["turn/interrupt", "terminals", "sigterm"].contains($0) }
        XCTAssertEqual(order, ["turn/interrupt", "terminals", "sigterm"], lines().joined(separator: "\n"))
        XCTAssertTrue(lines().contains("turn/interrupt thread-1"))
        // The fixture never confirms the interruption: logged, and the shutdown goes on.
        XCTAssertTrue(logged.contains { $0.hasPrefix("interrupting Codex turns") }, "\(logged)")
        XCTAssertTrue(logged.contains("the Codex host stopped"), "\(logged)")
        XCTAssertNil(c.host.record)
        XCTAssertNotEqual(kill(pid, 0), 0)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "turn-1", "the turn is kept for recovery")
    }
}
