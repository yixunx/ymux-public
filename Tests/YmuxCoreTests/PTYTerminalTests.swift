import XCTest
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The headless terminal backend on a real pseudo-terminal, with small shell scripts
/// standing in for an agent's CLI. Runs on macOS and Linux.
final class PTYTerminalTests: XCTestCase {
    private func plan(_ script: String, columns: Int = 120, rows: Int = 40) -> LaunchPlan {
        LaunchPlan(arguments: ["/bin/sh", "-c", script], workingDirectory: FileManager.default.temporaryDirectory.path,
                   environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()], unsetting: [], setting: [("TERM", "xterm-256color")], columns: columns, rows: rows)
    }
    private func exit(of process: PTYProcess, timeout: TimeInterval = 10) -> UInt32?? {
        let done = expectation(description: "exit"); nonisolated(unsafe) var status: UInt32?? = nil
        process.onExit { status = .some($0); done.fulfill() }
        wait(for: [done], timeout: timeout)
        return status
    }
    private func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() { if Date() > deadline { return XCTFail("timed out: " + what) }; usleep(20_000) }
    }

    /// Whether a process still runs. A killed process whose parent is gone can stay a
    /// zombie in a container whose PID 1 doesn't reap; it isn't running.
    static func alive(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else { return true }
        return stat.split(separator: ")").last?.split(separator: " ").first != "Z"
    }

    /// Whether `fd` is a terminal's primary end that this process has open.
    static func isOpenTerminal(_ fd: Int32) -> Bool {
        #if os(Linux)
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)"))?.hasSuffix("ptmx") == true
        #else
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(fd, F_GETPATH, &buffer) != -1 && String(cString: buffer).hasSuffix("ptmx")
        #endif
    }

    /// The terminal is closed once the program has ended, whether its output ended first (it
    /// exits) or its exit was seen first (a background child still holds the terminal), and only
    /// then: libdispatch must be done with the fd before it's closed (#429).
    func testTheTerminalIsClosedOnceTheProgramHasEndedWhicheverEndsFirst() throws {
        for script in ["printf done; exit 0", "sleep 1 & exit 0"] {
            // The program waits for a line, so the terminal is still open when checked. Only this
            // program's own terminal is: one from an earlier test can close meanwhile.
            let process = try PTYProcess(plan("read go; " + script))
            XCTAssertTrue(Self.isOpenTerminal(process.primary), script)
            process.write(Data("go\n".utf8))
            XCTAssertEqual(exit(of: process), .some(0), script)
            waitFor("the terminal of `\(script)` closed") { !Self.isOpenTerminal(process.primary) }
        }
    }

    func testOutputAndExitStatus() throws {
        let process = try PTYProcess(plan("printf 'hello from the agent\\n'; exit 3"))
        XCTAssertEqual(exit(of: process), .some(3))
        XCTAssertTrue(process.text().contains("hello from the agent"), process.text())
    }

    func testTheChildSeesTheSizeAndResizes() throws {
        // The fake CLI prints its terminal size (TIOCGWINSZ, via stty) at start and on SIGWINCH.
        let process = try PTYProcess(plan("trap 'echo size $(stty size)' WINCH; echo size $(stty size); while :; do sleep 0.05; done", columns: 100, rows: 30))
        defer { process.terminate(grace: 0.5) }
        waitFor("initial size") { process.text().contains("size 30 100") }
        process.resize(columns: 132, rows: 50)
        waitFor("resized") { process.text().contains("size 50 132") }
    }

    func testTheTerminalIsTheControllingTerminal() throws {
        let process = try PTYProcess(plan("if (exec 3</dev/tty) 2>/dev/null; then echo CTTY-yes; else echo CTTY-no; fi"))
        _ = exit(of: process)
        XCTAssertTrue(process.text().contains("CTTY-yes"), process.text())
    }

    func testLongPasteDoesNotBlockAttachAndSubmitStaysLast() throws {
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ready) }
        let process = try PTYProcess(plan("""
        stty raw -echo
        echo ready
        while ! test -f '\(ready.path)'; do sleep 0.05; done
        head -c 65540 | tail -c 4
        """))
        defer { if !process.hasExited { process.terminate() } }
        waitFor("ready") { process.text().contains("ready") }
        process.write(Data(repeating: 65, count: 65536))
        process.write(Data("DONE".utf8))
        let attached = expectation(description: "viewer can attach while the CLI isn't reading")
        DispatchQueue.global().async {
            let viewer = process.attach { _ in }
            process.detach(viewer)
            attached.fulfill()
        }
        wait(for: [attached], timeout: 3)
        try Data().write(to: ready)
        XCTAssertEqual(exit(of: process), .some(0))
        XCTAssertTrue(process.text().contains("DONE"))
    }

    func testInputReachesTheProgram() throws {
        let process = try PTYProcess(plan("read line; echo got:$line"))
        process.write(Data("typed\n".utf8))
        XCTAssertEqual(exit(of: process), .some(0))
        XCTAssertTrue(process.text().contains("got:typed"), process.text())
    }

    func testModesAreTrackedFromTheOutput() throws {
        // Alternate screen, hidden cursor, bracketed paste, keypad mode, kitty flags 1 pushed.
        let process = try PTYProcess(plan("printf '\\033[?1049h\\033[?25l\\033[?2004h\\033=\\033[>1u\\033[?1004h\\033[?1004l'; sleep 0.3"))
        _ = exit(of: process)
        XCTAssertEqual(process.modePrelude, "\u{1B}[?1049h\u{1B}[?25l\u{1B}[?2004h\u{1B}=\u{1B}[>1u")
    }

    func testTheStreamParsesSequencesSplitAcrossReads() {
        var stream = TerminalStream()
        let bytes = Array("Hi\u{1B}[?10".utf8) + Array("06;1000h\u{1B}]0;title\u{07}there\u{1B}[".utf8) + Array(">5u\u{1B}[=3;1u\u{1B}[<u\u{1B}[?2031h".utf8)
        for chunk in [bytes[0..<4], bytes[4..<9], bytes[9...]] { stream.feed(chunk) }
        XCTAssertEqual(stream.modes, [1006: true, 1000: true, 2031: true])
        XCTAssertEqual(stream.keyboardStack, [], "pushed 5, set to 3, popped")
        XCTAssertEqual(stream.text(), "Hithere", "escape sequences and the title are not text")
        var words = TerminalStream()
        words.feed(Array("Quick\u{1B}[1Csafety\u{1B}[3Ccheck\r\n\u{1B}[2GIs\u{1B}[5Gthis\u{1B}[10Gyours?".utf8))
        XCTAssertEqual(words.text(), "Quick safety   check\n Is this yours?", "cursor moves to the right leave spaces, as Claude Code draws them")
        stream.feed(Array("\u{1B}[?1006l\u{1B}c".utf8))
        XCTAssertEqual(stream.modePrelude, "", "a full reset clears every mode")
    }

    func testTerminateEndsTheWholeProcessGroup() throws {
        let process = try PTYProcess(plan("sleep 30 & echo child $!; wait"))
        waitFor("child started") { process.text().contains("child ") }
        let child = Int32(process.text().components(separatedBy: "child ").last!.prefix { $0.isNumber })!
        process.terminate(grace: 1)
        _ = exit(of: process)
        waitFor("background child gone") { !Self.alive(child) }
    }

    @MainActor func testTheBackendReportsAFailedStartToTheCoordinator() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-pty-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true)
        session.modelChoice = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "")
        c.state.sessions = [session]
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        try await backend.launch(session, plan: { self.plan("echo 'Error: not logged in'; exit 2") })
        XCTAssertTrue(c.embeddedAttachments.contains(session.id))
        XCTAssertTrue(backend.isRunning(session.id))
        let deadline = Date().addingTimeInterval(10)
        while backend.isRunning(session.id), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(c.embeddedAttachments.contains(session.id))
        let outcome = try XCTUnwrap(c.state.sessions.first?.lastOutcome)
        XCTAssertTrue(outcome.contains("exit status 2") && outcome.contains("Error: not logged in"), outcome)

        // stop reports the end at once, with no exit status, and ends the process.
        try await backend.launch(session, plan: { self.plan("while :; do sleep 0.1; done") })
        let process = try XCTUnwrap(backend.process(session.id))
        backend.stop(session.id)
        XCTAssertFalse(backend.isRunning(session.id)); XCTAssertFalse(c.embeddedAttachments.contains(session.id))
        XCTAssertEqual(c.state.sessions.first?.lastOutcome, "Claude terminal disconnected; refresh to resume and reconcile before dispatch")
        while !process.hasExited, Date() < deadline.addingTimeInterval(10) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(process.hasExited)
    }
}
