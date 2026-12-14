import XCTest
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// #390: a conversation's earlier process has exited before another one starts. A fake CLI that
/// takes a moment to exit stands in for Claude Code, on a real pseudo-terminal.
@MainActor final class AgentProcessTests: XCTestCase {
    private func directory() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-processes-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    /// A Claude session whose CLI writes `start` and `end` lines to `log`, and runs `onHangup` on SIGHUP and SIGTERM.
    private func fixture(_ root: URL, onHangup: String = "sleep 0.6") throws -> (c: Coordinator, id: String, backend: PTYTerminalBackend, log: URL) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("log"), executable = root.appendingPathComponent("fake-claude")
        try "#!/bin/sh\nend() { trap '' HUP TERM; \(onHangup); echo end $$ >> '\(log.path)'; exit 0; }\ntrap end HUP TERM\necho start $$ >> '\(log.path)'\nwhile :; do sleep 0.05; done\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.claudeExecutable = executable.path
        c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        var session = Session(projectID: root.path, title: "Lead", workspace: root.path)
        session.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        session.threadID = UUID().uuidString.lowercased(); session.reportedTurnID = "done"
        c.state.sessions = [session]
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        addTeardownBlock { @MainActor in backend.stopAll(); c.claudeTransport?.stop() }
        return (c, session.id, backend, log)
    }
    private func launch(_ c: Coordinator, _ id: String) async throws {
        let session = c.state.sessions.first { $0.id == id }!
        try await c.terminals!.launch(session, plan: { try await c.terminalCLILaunchPlan(id) })
    }
    private func lines(_ log: URL) -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { String($0.split(separator: " ")[0]) } }
    private func eventually(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() { if Date() > deadline { return XCTFail("timed out: " + what) }; try? await Task.sleep(nanoseconds: 20_000_000) }
    }
    /// A live process that isn't an agent's, standing in for one that won't exit.
    private func bystander() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep"); process.arguments = ["60"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }
    private func prefix(_ c: Coordinator, _ id: String, connection: String = UUID().uuidString) -> String {
        c.agentProcessFolder(c.state.sessions.first { $0.id == id }!).appendingPathComponent(connection + ".").path
    }

    func testAStartWaitsUntilTheStoppedProcessHasExited() async throws {
        let (c, id, backend, log) = try fixture(directory())
        try await launch(c, id)
        await eventually("first started") { lines(log) == ["start"] }
        let first = try XCTUnwrap(backend.process(id)).pid
        XCTAssertEqual(c.runningAgentProcesses(c.state.sessions[0]), [first])
        // Parking, archiving, moving a goal and Reconnect all end in this `stop`.
        backend.stop(id)
        XCTAssertFalse(backend.isRunning(id))
        try await launch(c, id)
        await eventually("second started") { lines(log).count == 3 }
        XCTAssertEqual(lines(log), ["start", "end", "start"], "never two at once")
        XCTAssertFalse(PTYTerminalTests.alive(first))
        XCTAssertEqual(c.runningAgentProcesses(c.state.sessions[0]).count, 1)
    }

    func testAProcessThatDoesntExitIsReportedAndNotKilled() async throws {
        let (c, id, backend, log) = try fixture(directory())
        c.agentExitWait = 0.3
        let stuck = try bystander()
        AgentProcess.record(stuck.processIdentifier, prefix: prefix(c, id))
        do { try await c.ensureTerminalCLI(id, timeout: 1); XCTFail("started a second process") }
        catch {
            XCTAssertTrue(error is NothingDelivered, "deliveries stay pending")
            XCTAssertTrue(error.localizedDescription.contains("PID \(stuck.processIdentifier)"), error.localizedDescription)
        }
        XCTAssertTrue(c.claudeStartProblems[id]?.contains("hasn't exited") == true)
        XCTAssertTrue(stuck.isRunning)
        XCTAssertFalse(backend.isRunning(id)); XCTAssertEqual(lines(log), [])
        // Once it's gone, trying again works.
        stuck.terminate(); stuck.waitUntilExit()
        try await launch(c, id)
        await eventually("started") { lines(log) == ["start"] }
    }

    func testTheRecordOutlivesYmux() async throws {
        let root = directory()
        let (c, id, backend, log) = try fixture(root, onHangup: "sleep 1")
        try await launch(c, id)
        await eventually("started") { lines(log) == ["start"] }
        // What a quit or a crash leaves behind: a process that is still exiting.
        let pid = try XCTUnwrap(backend.process(id)).pid
        kill(-pid, SIGHUP)
        // Another ymux, with the same files (one data folder belongs to one ymux at a time).
        let copy = root.appendingPathComponent("restarted"); try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent("data/claude"), to: copy.appendingPathComponent("claude"))
        let restarted = try Coordinator(directory: copy)
        XCTAssertEqual(restarted.runningAgentProcesses(c.state.sessions[0]), [pid])
        await eventually("exited") { restarted.runningAgentProcesses(c.state.sessions[0]).isEmpty }
    }

    func testStoppingWhileAStartWaitsCancelsIt() async throws {
        let (c, id, backend, log) = try fixture(directory())
        try await launch(c, id)
        await eventually("started") { lines(log) == ["start"] }
        backend.stop(id)
        let second = Task { try await self.launch(c, id) }
        await eventually("waiting") { backend.isRunning(id) }
        backend.stop(id)
        do { try await second.value; XCTFail("started after a stop") } catch {}
        await eventually("ended") { lines(log) == ["start", "end"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(lines(log), ["start", "end"])
        XCTAssertFalse(backend.isRunning(id))
    }

    func testAReusedPIDIsNotTheAgent() throws {
        let (c, id, _, _) = try fixture(directory())
        let other = try bystander(), session = c.state.sessions[0], pid = other.processIdentifier
        let record = prefix(c, id) + String(pid)
        try FileManager.default.createDirectory(at: c.agentProcessFolder(session), withIntermediateDirectories: true)
        try "1.2".write(toFile: record, atomically: true, encoding: .utf8)
        XCTAssertEqual(c.runningAgentProcesses(session), [], "another start time")
        try XCTUnwrap(AgentProcess.startToken(pid)).write(toFile: record, atomically: true, encoding: .utf8)
        XCTAssertEqual(c.runningAgentProcesses(session), [pid])
        // Files that aren't records, and processes that never were.
        for name in ["notes.txt", "x.12", UUID().uuidString + ".", UUID().uuidString + ".abc", UUID().uuidString + ".1", UUID().uuidString + ".2147483000"] {
            try "".write(to: c.agentProcessFolder(session).appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(c.runningAgentProcesses(session), [pid])
        #if canImport(Darwin)
        // A launch script's record says nothing but its date: a later process reuses the PID.
        try "".write(toFile: record, atomically: true, encoding: .utf8)
        XCTAssertEqual(c.runningAgentProcesses(session), [pid])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: record)
        XCTAssertEqual(c.runningAgentProcesses(session), [])
        #endif
        other.terminate(); other.waitUntilExit()
        XCTAssertNil(AgentProcess.startToken(pid))
    }

    #if canImport(Darwin)
    /// The Mac's terminal runs this script; it becomes the agent.
    func testTheLaunchScriptRecordsTheProcessItBecomes() throws {
        let (c, id, _, _) = try fixture(directory())
        let folder = c.agentProcessFolder(c.state.sessions[0]); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plan = LaunchPlan(arguments: ["/bin/sleep", "60"], workingDirectory: NSTemporaryDirectory(), environment: [:], unsetting: ["CLAUDECODE"], setting: [("TERM", "xterm")], processRecord: prefix(c, id))
        let script = c.directory.appendingPathComponent("it's.command")
        try plan.shellScript.write(to: script, atomically: true, encoding: .utf8)
        let shell = Process(); shell.executableURL = URL(fileURLWithPath: "/bin/zsh"); shell.arguments = ["-f", script.path]
        try shell.run(); defer { shell.terminate() }
        let deadline = Date().addingTimeInterval(10)
        while c.runningAgentProcesses(c.state.sessions[0]).isEmpty, Date() < deadline { usleep(20_000) }
        XCTAssertEqual(c.runningAgentProcesses(c.state.sessions[0]), [shell.processIdentifier])
        // ymux's own record of the same process doesn't replace it.
        AgentProcess.record(shell.processIdentifier, prefix: plan.processRecord!)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: plan.processRecord! + String(shell.processIdentifier))), Data())
        // A folder that can't be written to doesn't stop the agent.
        var unwritable = plan; unwritable.processRecord = "/nonexistent/x."; unwritable.arguments = ["/bin/echo", "ran"]
        try unwritable.shellScript.write(to: script, atomically: true, encoding: .utf8)
        let other = Process(), output = Pipe(); other.executableURL = URL(fileURLWithPath: "/bin/zsh"); other.arguments = ["-f", script.path]; other.standardOutput = output; other.standardError = output
        try other.run()
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "ran\n")
        other.waitUntilExit()
    }
    #endif

    /// A wrapper that starts Claude Code as its child: the plugin's PID counts too, but only below
    /// the process ymux started.
    func testThePluginsProcessIsFollowedBelowTheOneYmuxStarted() async throws {
        let (c, id, backend, log) = try fixture(directory())
        try await launch(c, id)
        await eventually("started") { lines(log) == ["start"] }
        let session = c.state.sessions[0], root = try XCTUnwrap(backend.process(id)).pid
        let stranger = try bystander()
        XCTAssertFalse(AgentProcess.isDescendant(stranger.processIdentifier, of: root))
        XCTAssertTrue(AgentProcess.isDescendant(stranger.processIdentifier, of: getpid()))
        let binding = c.claudePlugins[id]!.lastPathComponent
        for pid in [Int(stranger.processIdentifier), 1, 0, -5, Int.max] { _ = try await c.claudeRequest(id, operation: "process", body: ["binding": binding, "pid": pid]) }
        XCTAssertEqual(c.runningAgentProcesses(session), [root])
        // This test's own child, recorded as the connection's process, stands for the wrapper's.
        AgentProcess.record(getpid(), prefix: c.agentProcessPrefix(session)!)
        _ = try await c.claudeRequest(id, operation: "process", body: ["binding": binding, "pid": Int(stranger.processIdentifier)])
        XCTAssertEqual(Set(c.runningAgentProcesses(session)), [root, getpid(), stranger.processIdentifier])
    }

    /// The other host starts the goal only once its agents have exited here; a process that
    /// doesn't is an error, and the wait can be repeated.
    func testAMovedGoalsAgentsExitBeforeTheHandoverIsDone() async throws {
        let (c, id, _, _) = try fixture(directory())
        c.state.goalMoves = [GoalMove(id: "move", role: .source, rootGoalID: "g", goalIDs: ["g"], sessionIDs: [id], peerHostID: "h", peerName: "Coder", stage: .committed)]
        try await c.awaitMovedAgentsStopped("move", limit: 0.2)
        let stuck = try bystander()
        AgentProcess.record(stuck.processIdentifier, prefix: prefix(c, id))
        do { try await c.awaitMovedAgentsStopped("move", limit: 0.2); XCTFail("went on") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Lead") && error.localizedDescription.contains("Coder"), error.localizedDescription) }
        XCTAssertTrue(stuck.isRunning)
        stuck.terminate(); stuck.waitUntilExit()
        try await c.awaitMovedAgentsStopped("move", limit: 0.2)
    }

    func testUnusedConnectionFoldersAreRemoved() throws {
        let root = directory(), id = UUID().uuidString, stuck = try bystander()
        let session = root.appendingPathComponent("claude/\(id)"), processes = session.appendingPathComponent(AgentProcess.folderName)
        func folder() throws -> String {
            let name = UUID().uuidString
            try FileManager.default.createDirectory(at: session.appendingPathComponent(name + "/hooks"), withIntermediateDirectories: true)
            return name
        }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: session.appendingPathComponent(name).path) }
        let running = try folder(), ended = try folder(), unrecorded = try folder()
        AgentProcess.record(stuck.processIdentifier, prefix: processes.appendingPathComponent(running + ".").path)
        try "1.2".write(to: processes.appendingPathComponent(ended + ".2147483000"), atomically: true, encoding: .utf8)
        try "1.2".write(to: processes.appendingPathComponent(running + ".2147483000"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: session.appendingPathComponent("turn-ends"), withIntermediateDirectories: true)
        try "{}".write(to: session.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
        // A link that looks like a connection folder, to something that must stay.
        let outside = root.appendingPathComponent("outside"); try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = UUID().uuidString; try FileManager.default.createSymbolicLink(at: session.appendingPathComponent(link), withDestinationURL: outside)

        // The computer started before these were made, so any process could still use one.
        Coordinator.removeUnusedConnectionFolders(in: root, bootDate: Date().addingTimeInterval(-30 * 86400))
        XCTAssertTrue(exists(running)); XCTAssertTrue(exists(unrecorded), "nothing shows it isn't used")
        XCTAssertFalse(exists(ended), "its every recorded process has ended")
        XCTAssertTrue(exists("turn-ends") && exists("transcript.json") && exists(link) && FileManager.default.fileExists(atPath: outside.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: processes.appendingPathComponent(ended + ".2147483000").path), "its record goes with it")
        Coordinator.removeUnusedConnectionFolders(in: root, bootDate: nil)
        XCTAssertTrue(exists(unrecorded))
        // It started after they were made: only a recorded process that exists keeps one (a clock
        // that jumped), and a day's margin covers clock changes.
        Coordinator.removeUnusedConnectionFolders(in: root, bootDate: Date().addingTimeInterval(3600))
        XCTAssertTrue(exists(unrecorded))
        Coordinator.removeUnusedConnectionFolders(in: root, bootDate: Date().addingTimeInterval(2 * 86400))
        XCTAssertFalse(exists(unrecorded)); XCTAssertTrue(exists(running)); XCTAssertTrue(exists(link))
        stuck.terminate(); stuck.waitUntilExit()
        Coordinator.removeUnusedConnectionFolders(in: root, bootDate: nil)
        XCTAssertFalse(exists(running))
    }

    func testBootAndStartTimesAreRead() throws {
        let boot = try XCTUnwrap(AgentProcess.bootDate)
        XCTAssertLessThan(boot, Date()); XCTAssertGreaterThan(boot, Date(timeIntervalSince1970: 1_500_000_000))
        XCTAssertNotNil(AgentProcess.startToken(getpid()))
        XCTAssertEqual(AgentProcess.startToken(getpid()), AgentProcess.startToken(getpid()))
        XCTAssertEqual(AgentProcess.parent(getpid()), getppid())
    }
}
