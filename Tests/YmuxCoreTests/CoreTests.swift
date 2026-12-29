import XCTest
@testable import YmuxCore

final class CoreTests: XCTestCase {
    func testSharedInteractionStillRejectsStaleRevisionAndBusyWork() throws {
        var s = Session(projectID: "meta", title: "worker", workspace: "/tmp")
        s.revision = 2
        XCTAssertThrowsError(try ControlPolicy.validate(session: s, expectedRevision: 1, caller: "manager"))
        XCTAssertNoThrow(try ControlPolicy.validate(session: s, expectedRevision: 2, caller: "manager"))
        XCTAssertNoThrow(try ControlPolicy.validate(session: s, expectedRevision: 2, caller: "human"))
        s.activeTurn = "turn"
        XCTAssertThrowsError(try ControlPolicy.validate(session: s, expectedRevision: 2, caller: "human"))
    }
    func testProjectNamesRejectTraversalAndShellSyntax() {
        for name in ["../escape", "/tmp/foo", ".hidden", "foo/bar", "$(command)", "", "a b"] { XCTAssertFalse(ControlPolicy.safeProjectName(name), name) }
        XCTAssertTrue(ControlPolicy.safeProjectName("49_test-project"))
    }
    func testSQLiteRoundTripKeepsIdentityControlAndReceipts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("test.sqlite"))
        var snapshot = Snapshot(); var s = Session(projectID: "other-project", title: "Worker", workspace: "/tmp")
        s.threadID = "persistent-thread"; s.revision = 7; s.archived = true
        snapshot.sessions = [s]; snapshot.toolResults["call-1"] = "pending"
        try store.save(snapshot, event: "test")
        let loaded = try store.load()
        XCTAssertEqual(loaded.sessions.first?.id, s.id); XCTAssertEqual(loaded.sessions.first?.threadID, "persistent-thread"); XCTAssertEqual(loaded.sessions.first?.revision, 7); XCTAssertEqual(loaded.toolResults["call-1"], "pending")
    }
    @MainActor func testMetaHomeDoesNotFilterProjectCatalog() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects")
        for name in ["meta", "alpha", "beta"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.path; c.state.settings.metaProject = root.appendingPathComponent("meta").path; c.discoverProjects()
        XCTAssertEqual(Set(c.projects.map(\.name)), Set(["meta", "alpha", "beta"]))
        let created = try c.createProject(name: "gamma", goal: "Test project")
        XCTAssertEqual(created.name, "gamma"); XCTAssertTrue(FileManager.default.fileExists(atPath: created.path + "/PROJECT.md"))
        XCTAssertThrowsError(try c.createProject(name: "gamma", goal: "Duplicate"))
        XCTAssertThrowsError(try c.createProject(name: "../outside", goal: "Invalid"))
    }
    func testShellArgumentQuoting() {
        XCTAssertEqual(CodexHost.quote("hello's world"), "'hello'\\''s world'")
    }
    @MainActor func testTerminalLauncherResolvesRuntimeWithFinderPATH() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux launcher \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = dir.appendingPathComponent("custom bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("codex")
        let runtime = bin.appendingPathComponent("ymux-test-runtime")
        try "#!/usr/bin/env ymux-test-runtime\n".write(to: cli, atomically: true, encoding: .utf8)
        try "#!/bin/sh\nprintf 'YMUX_RUNTIME_FOUND'\n".write(to: runtime, atomically: true, encoding: .utf8)
        for file in [cli, runtime] { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        let record = HostRecord(endpoint: "ws://127.0.0.1:1", pid: 0, executable: cli.path, version: "test", instanceID: "test")
        try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("host.json"))
        try "test-token".write(to: dir.appendingPathComponent("host-token"), atomically: true, encoding: .utf8)
        let host = try CodexHost(directory: dir)
        let script = dir.appendingPathComponent("terminal.command")
        try host.terminalCommand(threadID: "thread", cwd: dir.path).write(to: script, atomically: true, encoding: .utf8)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = [script.path]
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "ZDOTDIR": dir.path]
        let output = Pipe(); p.standardOutput = output; p.standardError = output
        try p.run(); let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, text)
        XCTAssertEqual(text, "YMUX_RUNTIME_FOUND")
    }
    /// Embedded terminals run their script with `zsh -f` (#209), or POSIX sh on Linux
    /// (`CodexHost.scriptShell`): no startup files, and the script still finds Codex,
    /// enters the workspace and passes the token.
    @MainActor func testEmbeddedTerminalScriptRunsWithoutStartupFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux embedded \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = dir.appendingPathComponent("custom bin"), work = dir.appendingPathComponent("work space")
        for folder in [bin, work] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let cli = bin.appendingPathComponent("codex")
        try "#!/bin/sh\nprintf '%s|%s|%s' \"$PWD\" \"$YMUX_CODEX_TOKEN\" \"$*\"\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let ran = dir.appendingPathComponent("zshrc-ran")
        try "touch \(CodexHost.quote(ran.path))\n".write(to: dir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let record = HostRecord(endpoint: "ws://127.0.0.1:1", pid: 0, executable: cli.path, version: "test", instanceID: "test")
        try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("host.json"))
        try "test-token".write(to: dir.appendingPathComponent("host-token"), atomically: true, encoding: .utf8)
        let host = try CodexHost(directory: dir)
        let script = dir.appendingPathComponent("embedded.command")
        try host.terminalCommand(threadID: "thread", cwd: work.path, loginShell: false).write(to: script, atomically: true, encoding: .utf8)
        let shell = CodexHost.scriptShell.split(separator: " ").map(String.init)
        XCTAssertTrue(try String(contentsOf: script, encoding: .utf8).hasPrefix("#!" + CodexHost.scriptShell + "\n"))
        let p = Process(); p.executableURL = URL(fileURLWithPath: shell[0]); p.arguments = shell.dropFirst() + [script.path]
        // ENV: what an interactive POSIX sh would source; a script mustn't.
        p.environment = ["PATH": "/usr/bin:/bin", "ZDOTDIR": dir.path, "HOME": dir.path, "ENV": dir.appendingPathComponent(".zshrc").path]
        let output = Pipe(); p.standardOutput = output; p.standardError = output
        try p.run(); let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, text)
        XCTAssertEqual(text, work.resolvingSymlinksInPath().path + "|test-token|resume --remote ws://127.0.0.1:1 --remote-auth-token-env YMUX_CODEX_TOKEN thread")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path), "startup files ran")
    }
    func testUnknownOutcomeCannotBeRedispatched() {
        var s = Session(projectID: "beta", title: "worker", workspace: "/tmp")
        s.activity = "Unknown"
        XCTAssertThrowsError(try ControlPolicy.validate(session: s, expectedRevision: 0, caller: "manager"))
    }
    func testSecondWriterIsRejected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("state.sqlite")
        let first = try Store(url: url)
        try withExtendedLifetime(first) { XCTAssertThrowsError(try Store(url: url)) }
        XCTAssertNoThrow(try first.load())
    }
    @MainActor func testExternalTurnAdvancesRevisionAndRequestResolutionCorrelates() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var s = Session(projectID: "beta", title: "worker", workspace: "/tmp"); s.threadID = "thread"
        c.state.sessions = [s]
        c.client.onNotification?("turn/started", ["threadId": "thread", "turn": ["id": "turn"]])
        XCTAssertEqual(c.state.sessions[0].revision, 1)
        await c.client.onRequest?(42, "item/tool/requestUserInput", ["threadId": "thread"])
        await c.client.onRequest?(43, "item/tool/requestUserInput", ["threadId": "thread"])
        XCTAssertEqual(c.attention.count, 2)
        let old = c.attention[0]
        c.client.onNotification?("serverRequest/resolved", ["requestId": 42])
        XCTAssertEqual(c.attention.map { jsonText($0.wireID) }, ["43"])
        do { try await c.answer(old, response: [:]); XCTFail("Stale reply was accepted") } catch { }
        c.client.onNotification?("turn/completed", ["threadId": "thread", "turn": ["id": "older-turn", "status": "completed"]])
        XCTAssertEqual(c.state.sessions[0].activeTurn, "turn")
    }

    @MainActor func testAttachedTerminalPreservesRevisionAndBlocksArchiving() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        let session = Session(projectID: "beta", title: "Worker", workspace: "/tmp")
        c.state.sessions = [session]
        c.embeddedAttachments.insert(session.id)
        XCTAssertEqual(c.state.sessions[0].revision, 0)
        XCTAssertTrue(c.terminalIsOpen(session.id))
        XCTAssertFalse(c.externalTerminalIsOpen(session.id))
        XCTAssertThrowsError(try c.archive(session.id))
        c.embeddedAttachments.remove(session.id)
        try c.archive(session.id)
        XCTAssertTrue(c.state.sessions[0].archived)
    }
    @MainActor func testBusyHostDoesNotDetachEmbeddedTerminalsForRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: "beta", title: "Worker", workspace: "/tmp"); session.activeTurn = "running"
        c.state.sessions = [session]
        var detached = false; c.fakeTerminals.onStopAll = { detached = true }
        do { try await c.restartHost(); XCTFail("Restart should be rejected") } catch { }
        XCTAssertFalse(detached)
    }

    @MainActor func testUnloadedBlankThreadResumesBeforeReplacing() async throws {
        let session = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        var calls: [String] = []
        let result = try await ThreadRecovery.restore(session: session, hasReceipt: false,
            read: { calls.append("read"); throw YmuxError.message(#"{"code":-32600,"message":"thread not loaded: old"}"#) },
            resume: { calls.append("resume"); throw YmuxError.message("no rollout found for thread id old") },
            start: { calls.append("start"); return ["thread": ["id": "new"]] })
        XCTAssertEqual(calls, ["read", "resume", "start"])
        XCTAssertEqual(string(object(result["thread"])["id"]), "new")
    }
    @MainActor func testControlOnlyRevisionDoesNotPreventBlankRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        session.threadID = "old"; c.state.sessions = [session]
        c.state.sessions[0].revision = 1 // A legacy takeover before any work was sent.
        let saved = c.state.sessions[0]
        XCTAssertEqual(saved.revision, 1)
        XCTAssertTrue(saved.intent.isEmpty)
        XCTAssertTrue(c.state.receipts.isEmpty)
        let result = try await ThreadRecovery.restore(session: saved, hasReceipt: false,
            read: { throw YmuxError.message("thread not loaded: old") },
            resume: { throw YmuxError.message("no rollout found for thread id old") },
            start: { ["thread": ["id": "new"]] })
        XCTAssertEqual(string(object(result["thread"])["id"]), "new")
    }
    @MainActor func testUnloadedPersistedThreadKeepsConversation() async throws {
        let session = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        for readThrows in [true, false] {
            let result = try await ThreadRecovery.restore(session: session, hasReceipt: false,
                read: {
                    if readThrows { throw YmuxError.message("thread not loaded: old") }
                    return ["thread": ["id": "old", "status": ["type": "notLoaded"]]]
                },
                resume: { ["thread": ["id": "old"]] },
                start: { XCTFail("Saved conversation must not be replaced"); return [:] })
            XCTAssertEqual(string(object(result["thread"])["id"]), "old")
        }
    }
    @MainActor func testRecoveryDoesNotReplaceEvidenceOfWorkOrAmbiguousFailure() async throws {
        let blank = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        var cases: [(Session, Bool)] = [(blank, true)]
        var s = blank; s.intent = "Sent work"; cases.append((s, false))
        s = blank; s.activeTurn = "turn"; cases.append((s, false))
        s = blank; s.latestOutput = "Human terminal output"; cases.append((s, false))
        s = blank; s.lastOutcome = "completed"; cases.append((s, false))
        for (session, hasReceipt) in cases {
            do {
                _ = try await ThreadRecovery.restore(session: session, hasReceipt: hasReceipt,
                    read: { XCTFail("Must resume established conversation"); return [:] },
                    resume: { throw YmuxError.message("no rollout found") },
                    start: { XCTFail("Must preserve conversation binding"); return [:] })
                XCTFail("Expected missing-rollout error")
            } catch { XCTAssertTrue(error.localizedDescription.contains("no rollout found")) }
        }
        for failure in ["thread/resume timed out; outcome may be unknown", "permission denied", "thread not found"] {
            do {
                _ = try await ThreadRecovery.restore(session: blank, hasReceipt: false,
                    read: { throw YmuxError.message("thread not loaded: old") },
                    resume: { throw YmuxError.message(failure) },
                    start: { XCTFail("Ambiguous failure must not replace binding"); return [:] })
                XCTFail("Expected recovery error")
            } catch { XCTAssertEqual(error.localizedDescription, failure) }
        }
    }

    func testWorkerGroupGeometryRoundTripAndLegacySession() throws {
        var session = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        let legacy = try JSONEncoder().encode(session)
        XCTAssertNil(try JSONDecoder().decode(Session.self, from: legacy).workerGroupWidth)
        session.workerGroupWidth = 853; session.workerGroupHeight = 611
        let loaded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(loaded.workerGroupWidth, 853); XCTAssertEqual(loaded.workerGroupHeight, 611)
        XCTAssertEqual(loaded.id, session.id)
    }

}
