import XCTest
@testable import YmuxCore
import YmuxProtocol

/// #337: Mac settings -> memory-pipe host -> real Claude-like PTY, including no viewer.
@MainActor final class TerminalAppearanceTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }

    private struct Setup { let c: Coordinator; let backend: PTYTerminalBackend; let service: HostService; let root: URL }
    private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-appearance-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let backend = PTYTerminalBackend(model: c); c.terminals = backend
        return Setup(c: c, backend: backend, service: HostService(model: c, ymuxVersion: "9.9.9"), root: root)
    }
    private func remote(_ s: Setup, settings: @escaping () -> Settings) -> RemoteHost {
        let pipe = MemoryPipe(); pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        return RemoteHost(config: RemoteHostConfig(name: "test", command: "fixture"), cacheDirectory: nil, baseSettings: settings,
                          connector: { _ in RemoteLink(connection: pipe.client, stop: { pipe.client.close() }) })
    }
    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline { if condition() { return }; try? await Task.sleep(for: .milliseconds(20)) }
        XCTFail("Timed out: " + what)
    }
    /// Uses raw mode to record exactly the control responses an interactive CLI receives.
    /// No Claude login, model call, terminal attachment or window is needed.
    private func launch(_ s: Setup, provider: AgentProvider = .claude, subscribe: Bool = true) async throws -> (Session, PTYProcess, URL) {
        var session = Session(projectID: s.root.path, title: "Agent", workspace: s.root.path, manager: true)
        session.modelChoice = ModelChoice(provider: provider, model: provider == .claude ? "claude-haiku-5-5" : "gpt-6-luna", effort: "")
        s.c.state.sessions.append(session)
        let bytes = s.root.appendingPathComponent(session.id + ".bytes")
        let environment = s.root.appendingPathComponent(session.id + ".env")
        let script = "stty raw -echo; printf '%s' \"$COLORFGBG\" > " + CodexHost.quote(environment.path)
            + "; printf '" + (subscribe ? "\\033[?2031h" : "") + "\\033]11;?\\007\\033[c'; cat > " + CodexHost.quote(bytes.path)
        try await s.backend.launch(session, plan: {
            LaunchPlan(arguments: ["/bin/sh", "-c", script], workingDirectory: s.root.path, environment: ["PATH": "/bin:/usr/bin", "COLORFGBG": "inherited"])
        })
        let process = try XCTUnwrap(s.backend.process(session.id))
        if subscribe { await eventually("CLI has enabled notifications") { process.modes.modes[2031] == true } }
        else { await eventually("CLI has started") { FileManager.default.fileExists(atPath: environment.path) } }
        return (session, process, bytes)
    }
    private func bytes(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }

    func testMacThemeChangesReachRunningClaudeWithoutAViewerAndNewClaudeStartsLight() async throws {
        let s = try fixture()
        var mac = Settings(); mac.theme = WorkspaceTheme.black.id
        let host = remote(s, settings: { mac })
        host.start(); defer { host.stop(); s.backend.stopAll() }
        await eventually("connected with dark appearance") { host.link == .connected && s.backend.appearance?.background == "000000" }
        let (first, process, output) = try await launch(s)
        await eventually("startup OSC query answered while detached") { self.bytes(output) == HostAPI.TerminalAppearance(background: "000000").backgroundReply + Data("\u{1B}[?1;2c".utf8) }
        XCTAssertFalse(process.modePrelude.contains("2031"), "the host owns scheme reports, not each viewer")
        XCTAssertEqual(try String(contentsOf: s.root.appendingPathComponent(first.id + ".env"), encoding: .utf8), "15;0")

        mac.theme = WorkspaceTheme.githubLight.id
        host.localSettingsChanged(mac) // the same call used by RemoteHosts' appearance subscription
        let light = HostAPI.TerminalAppearance(background: mac.workspaceTheme.terminal)
        await eventually("Mac change notified the detached Claude") { self.bytes(output).suffix(light.report.count) == light.report }
        XCTAssertEqual(s.backend.appearance, light)
        let (second, _, secondOutput) = try await launch(s)
        await eventually("new Claude reads the Mac's current background") { self.bytes(secondOutput) == light.backgroundReply + Data("\u{1B}[?1;2c".utf8) }
        XCTAssertEqual(try String(contentsOf: s.root.appendingPathComponent(second.id + ".env"), encoding: .utf8), "0;15")
        mac.theme = WorkspaceTheme.black.id; host.localSettingsChanged(mac)
        let dark = HostAPI.TerminalAppearance(background: "000000")
        await eventually("both existing Claude terminals switch back") {
            self.bytes(output).suffix(dark.report.count) == dark.report && self.bytes(secondOutput).suffix(dark.report.count) == dark.report
        }
    }

    func testClaudeReceivesThemeChangesEvenWhenItsStartupProbeDidNotSubscribe() async throws {
        let s = try fixture(); defer { s.backend.stopAll() }
        s.backend.setAppearance(.init(background: "000000"))
        let (_, process, output) = try await launch(s, subscribe: false)
        await eventually("initial query answered") { !self.bytes(output).isEmpty }
        XCTAssertNil(process.modes.modes[2031])
        let light = HostAPI.TerminalAppearance(background: "ffffff")
        s.backend.setAppearance(light)
        await eventually("Claude listener receives a change without its earlier capability probe") { self.bytes(output).suffix(light.report.count) == light.report }
        // In particular Escape remains ordinary terminal input, with no filtering/delay.
        process.write(Data([0x1B]))
        await eventually("Escape reaches the CLI immediately") { self.bytes(output).last == 0x1B }
    }

    func testAlreadyRunningClaudeIsUpdatedOnConnectAndTheLatestMacWins() async throws {
        let s = try fixture()
        let (_, _, output) = try await launch(s)
        XCTAssertTrue(bytes(output).isEmpty, "an old client has supplied no appearance")
        var mac = Settings(); mac.theme = WorkspaceTheme.githubLight.id
        let first = remote(s, settings: { mac }); first.start()
        defer { first.stop(); s.backend.stopAll() }
        await eventually("existing Claude notified on first Mac connection") { self.bytes(output) == HostAPI.TerminalAppearance(background: mac.workspaceTheme.terminal).report }
        let second = remote(s, settings: { Settings() }); second.start(); defer { second.stop() }
        await eventually("second Mac won on connection") { second.link == .connected && s.backend.appearance?.background == Settings().workspaceTheme.terminal }
        mac.theme = WorkspaceTheme.catppuccinLatte.id; first.localSettingsChanged(mac)
        await eventually("first Mac won on change") { s.backend.appearance?.background == mac.workspaceTheme.terminal }
    }

    func testOldHostReceivesNoAppearanceMethodAndOldClientKeepsExistingBehavior() async throws {
        let s = try fixture()
        s.service.withheldFeatures = [HostAPI.Feature.terminalAppearance.rawValue]
        let pipe = MemoryPipe(); pipes.append(pipe)
        let calls = Calls()
        pipe.setPolicy(toHost: { line, _ in calls.add(line); return .deliver }, toClient: nil)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient()
        try await client.connect(pipe.client, protocols: [2], terminalAppearance: .init(background: "ffffff"))
        let sent = try await client.setTerminalAppearance(.init(background: "000000"))
        XCTAssertFalse(sent); XCTAssertNil(s.backend.appearance)
        XCTAssertFalse(calls.lines.contains { $0.contains("terminal.setAppearance") })
        await client.disconnect()

        let newer = try fixture(), legacyPipe = MemoryPipe(); pipes.append(legacyPipe)
        newer.service.serve(legacyPipe.host, caller: .human(via: "old-client"))
        let oldClient = HostClient(); try await oldClient.connect(legacyPipe.client, protocols: [2])
        defer { newer.backend.stopAll() }
        let (session, process, _) = try await launch(newer)
        XCTAssertNil(newer.backend.appearance)
        XCTAssertTrue(process.modePrelude.contains("2031"), "legacy viewer may still answer the CLI's queries")
        XCTAssertEqual(try String(contentsOf: newer.root.appendingPathComponent(session.id + ".env"), encoding: .utf8), "inherited")
        await oldClient.disconnect()
    }

    func testAppearancePrecedesQueuedCommandsAndInvalidColorsAreRejected() async throws {
        let s = try fixture(), pipe = MemoryPipe(); pipes.append(pipe)
        let calls = Calls()
        pipe.setPolicy(toHost: { line, _ in calls.add(line); return .deliver }, toClient: nil)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient()
        await client.send(.create(.init(title: "Queued", requestID: UUID().uuidString, workState: "human", humanAction: "Wait")))
        try await client.connect(pipe.client, protocols: [2], terminalAppearance: .init(background: "ABCDEF"))
        let methods = calls.lines.compactMap { line in (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["method"] as? String }
        XCTAssertLessThan(try XCTUnwrap(methods.firstIndex(of: "terminal.setAppearance")), try XCTUnwrap(methods.firstIndex(of: "goal.create")))
        XCTAssertEqual(s.backend.appearance?.background, "abcdef")
        do { try await client.setTerminalAppearance(.init(background: "bad\u{1b}")); XCTFail("accepted control characters") }
        catch let failure as HostAPI.Failure { XCTAssertEqual(failure.code, "bad_request") }
        XCTAssertEqual(s.backend.appearance?.background, "abcdef")
        await client.disconnect()
    }

    func testCodexPTYIsNotChangedByClaudeAppearanceSynchronization() async throws {
        let s = try fixture(); defer { s.backend.stopAll() }
        s.backend.setAppearance(.init(background: "ffffff"))
        let (session, process, output) = try await launch(s, provider: .codex)
        XCTAssertTrue(bytes(output).isEmpty)
        XCTAssertTrue(process.modePrelude.contains("2031"))
        XCTAssertEqual(try String(contentsOf: s.root.appendingPathComponent(session.id + ".env"), encoding: .utf8), "inherited")
    }

    func testSplitColorQueriesAreAnsweredOnceAndOtherBytesArePreserved() {
        let appearance = HostAPI.TerminalAppearance(background: "123456")
        let sequence = Data("a\u{1B}]11;?\u{07}b\u{1B}]11;?\u{1B}\\c\u{1B}[?2031$p\u{1B}[?996n\u{1B}[?2031h\u{1B}[?2031l\u{1B}[c\u{1B}[0cd\u{1B}[31mred\u{1B}[0m\u{1B}]0;title\u{07}".utf8)
        for split in 0...sequence.count {
            var filter = TerminalAppearanceFilter()
            let a = filter.output(sequence.prefix(split), appearance: appearance)
            let b = filter.output(sequence.suffix(sequence.count - split), appearance: appearance)
            XCTAssertEqual(a.data + b.data, Data("abcd\u{1B}[31mred\u{1B}[0m\u{1B}]0;title\u{07}".utf8))
            XCTAssertEqual(a.reply + b.reply, appearance.backgroundReply + appearance.backgroundReply + Data("\u{1B}[?2031;2$y".utf8) + appearance.report + Data("\u{1B}[?1;2c\u{1B}[?1;2c".utf8))
        }
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var values: [String] = []
        func add(_ line: String) { lock.withLock { values.append(line) } }
        var lines: [String] { lock.withLock { values } }
    }
}
