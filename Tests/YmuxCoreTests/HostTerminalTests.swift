import XCTest
@testable import YmuxCore
@testable import YmuxProtocol

/// Remote terminals (step 6c): a client attaches to an agent's pseudo-terminal on a
/// headless host over the host API, gets its modes, a redraw at its size, the output,
/// and types and resizes. Over `MemoryPipe`, on macOS and Linux.
@MainActor final class HostTerminalTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    /// Collects a terminal's events from the client's actor.
    final class Sink: @unchecked Sendable {
        private let lock = NSLock(); private var bytes = Data(); private var events: [TerminalEvent] = []
        func add(_ event: TerminalEvent) { lock.withLock { events.append(event); if case .output(_, let data) = event { bytes.append(data) } } }
        var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
        var all: [TerminalEvent] { lock.withLock { events } }
        func clear() { lock.withLock { bytes = Data() } }
    }

    private struct Setup { let c: Coordinator; let backend: PTYTerminalBackend; let service: HostService; let session: Session }
    /// A host whose agent is a shell script: it sets bracketed paste, says its size on
    /// each SIGWINCH, and answers each line with `got:<line>`.
    private func fixture(script: String? = nil) async throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-hostterm-" + UUID().uuidString)
        roots.append(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        var session = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        session.modelChoice = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "")
        c.state.sessions = [session]
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        let body = script ?? "printf '\\033[?2004h'; trap 'echo size:$(stty size)' WINCH; echo ready; while :; do read line && echo \"got:$line\"; done"
        try await backend.launch(session, plan: { LaunchPlan(arguments: ["/bin/sh", "-c", body], workingDirectory: root.path, environment: ProcessInfo.processInfo.environment) })
        let process = try XCTUnwrap(backend.process(session.id))
        await eventually("the program started") { process.text().contains("ready") }
        return Setup(c: c, backend: backend, service: HostService(model: c, hostName: "term-test", ymuxVersion: "9.9.9"), session: session)
    }
    private func eventually(_ what: String, seconds: Double = 15, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out: \(what)")
    }
    /// Pipes stay open for the test (a pipe closes when it goes away).
    private var pipes: [MemoryPipe] = []
    private func connect(_ service: HostService) async throws -> HostClient {
        let pipe = MemoryPipe(), client = HostClient()
        pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "test"))
        try await client.connect(pipe.client, protocols: [2, 1])
        return client
    }

    func testAClientAttachesTypesResizesAndDetaches() async throws {
        let s = try await fixture()
        let client = try await connect(s.service)
        let hello = await client.hello
        XCTAssertEqual(hello?.supports(.terminals), true)

        let sink = Sink()
        let (attached, writer) = try await client.attachTerminal(sessionID: s.session.id, columns: 100, rows: 30)
        await client.setTerminalSink(attached.terminalID) { sink.add($0) }
        XCTAssertTrue(attached.prelude.contains("\u{1B}[?2004h"), attached.prelude)
        XCTAssertTrue(attached.recentText.contains("ready"))
        // The program redraws at the client's size.
        await eventually("size after attach") { sink.text.contains("size:30 100") }

        writer.input(Data("hello\n".utf8))
        await eventually("the program's answer") { sink.text.contains("got:hello") }
        writer.resize(columns: 80, rows: 24)
        await eventually("size after resize") { sink.text.contains("size:24 80") }
        XCTAssertEqual(s.service.terminals.count, 1)

        // Detaching stops the output; the agent keeps running.
        writer.detach()
        await eventually("detached") { s.service.terminals.count == 0 }
        sink.clear()
        s.backend.process(s.session.id)?.write(Data("after\n".utf8))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(sink.text.contains("got:after"))
        XCTAssertTrue(s.backend.isRunning(s.session.id))
    }

    func testAntigravityTerminalAttachmentRequiresHostSupport() async throws {
        let s = try await fixture()
        defer { s.backend.stopAll() }
        s.c.state.sessions[0].modelChoice = ModelChoice(provider: .agy, model: "helium", effort: "low")
        let client = try await connect(s.service)
        s.service.withheldFeatures.insert(HostAPI.Feature.agyHarness.rawValue)
        do { _ = try await client.attachTerminal(sessionID: s.session.id, columns: 100, rows: 30); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Antigravity")) }
        s.service.withheldFeatures = []
        let (attached, writer) = try await client.attachTerminal(sessionID: s.session.id, columns: 100, rows: 30)
        XCTAssertTrue(attached.recentText.contains("ready"))
        writer.detach()
    }

    func testAttachingAtTheSameSizeStillRedraws() async throws {
        let s = try await fixture()
        let client = try await connect(s.service)
        let first = Sink()
        let (a, w) = try await client.attachTerminal(sessionID: s.session.id, columns: 90, rows: 20)
        await client.setTerminalSink(a.terminalID) { first.add($0) }
        await eventually("first size") { first.text.contains("size:20 90") }
        w.detach()
        let second = Sink()
        let (b, _) = try await client.attachTerminal(sessionID: s.session.id, columns: 90, rows: 20)
        await client.setTerminalSink(b.terminalID) { second.add($0) }
        // One row shorter, then back: the program sees a change and redraws.
        await eventually("redraw at the same size") { second.text.contains("size:20 90") }
    }

    func testOnlyTheAttachingConnectionTypesAndTheEndIsReported() async throws {
        let s = try await fixture(script: "echo ready; read line; echo \"got:$line\"; exit 3")
        let client = try await connect(s.service), other = try await connect(s.service)
        let sink = Sink()
        let (attached, writer) = try await client.attachTerminal(sessionID: s.session.id, columns: 80, rows: 24)
        await client.setTerminalSink(attached.terminalID) { sink.add($0) }
        // Another connection can't type into it.
        let intruder = await TerminalWriter.forTesting(other, terminalID: attached.terminalID)
        intruder?.input(Data("evil\n".utf8))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(sink.text.contains("got:evil"))
        writer.input(Data("bye\n".utf8))
        await eventually("ended") { sink.all.contains { if case .ended = $0 { return true }; return false } }
        XCTAssertTrue(sink.text.contains("got:bye"))
        XCTAssertEqual(sink.all.last, .ended(status: 3, reason: "exited"))
        XCTAssertEqual(s.service.terminals.count, 0)
    }

    func testAHostWithoutPseudoTerminalsDoesntOfferThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-hostterm-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root)
        let session = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        c.state.sessions = [session]
        let service = HostService(model: c, hostName: "mac", ymuxVersion: "9.9.9")
        let client = try await connect(service)
        let hello = await client.hello
        XCTAssertEqual(hello?.supports(.terminals), false)
        do { _ = try await client.attachTerminal(sessionID: session.id, columns: 80, rows: 24); XCTFail("attached") }
        catch let failure as HostAPI.Failure {
            XCTAssertEqual(failure.code, HostAPI.ErrorCode.rejected.rawValue)
            // The Mac's "Couldn't attach" note shows the host's reason (#275).
            XCTAssertEqual(failure.localizedDescription, "This host shows its agents' terminals in its own window")
        }
    }

    func testOutputIsBatchedAndOrdered() async throws {
        let s = try await fixture(script: "echo ready; read go; i=0; while [ $i -lt 2000 ]; do echo line$i; i=$((i+1)); done; echo done-all; while :; do sleep 1; done")
        let client = try await connect(s.service)
        let sink = Sink()
        let (attached, writer) = try await client.attachTerminal(sessionID: s.session.id, columns: 80, rows: 24)
        await client.setTerminalSink(attached.terminalID) { sink.add($0) }
        writer.input(Data("go\n".utf8))
        await eventually("all output") { sink.text.contains("done-all") }
        let outputs = sink.all.compactMap { event -> Int? in if case .output(let seq, _) = event { return seq }; return nil }
        XCTAssertEqual(outputs, Array(1...outputs.count), "sequence numbers in order without gaps")
        XCTAssertLessThan(outputs.count, 2000, "lines are batched into fewer events")
        let text = sink.text
        var last = -1
        for i in stride(from: 0, to: 2000, by: 250) {
            guard let range = text.range(of: "line\(i)\r\n") else { XCTFail("line\(i) missing"); continue }
            let at = text.distance(from: text.startIndex, to: range.lowerBound)
            XCTAssertGreaterThan(at, last); last = at
        }
    }
}

extension TerminalWriter {
    /// A writer on another client's connection, to check the host refuses it.
    static func forTesting(_ client: HostClient, terminalID: String) async -> TerminalWriter? {
        await client.writerForTesting(terminalID)
    }
}
extension HostClient {
    func writerForTesting(_ terminalID: String) -> TerminalWriter? { connection.map { TerminalWriter(connection: $0, terminalID: terminalID) } }
}
