import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class AgyRemoteTests: XCTestCase {
    private func wait(_ f: () -> Bool) async throws {
        for _ in 0..<500 { if f() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Antigravity fixture did not converge")
    }

    func testCatalogOptInPerHostDefaultAndOlderPeers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = try Coordinator(directory: root.appendingPathComponent("mac"))
        let local = try AgyCatalog.parse("helium-low\tHelium")
        let low = local[0].choices[0]
        mac.state.settings.modelCatalog = local
        XCTAssertEqual(mac.state.settings.modelsForRemoteHosts.enabledAgy, [])
        var hosts: [RemoteHost] = [], servers: [Coordinator] = [], services: [HostService] = []
        for name in ["one", "two", "old"] {
            let c = try Coordinator(directory: root.appendingPathComponent(name))
            c.agyHelper = URL(fileURLWithPath: "/bin/sh"); c.state.settings.agyExecutable = "/bin/sh"
            c.agyConfigDirectory = c.directory.appendingPathComponent("config")
            c.state.settings.modelCatalog = try AgyCatalog.parse("helium-low\tHelium\nhelium-medium\tMedium\nother\tOther")
            let service = HostService(model: c, hostName: name, ymuxVersion: "test")
            if name == "old" { service.withheldFeatures = [HostAPI.Feature.agyHarness.rawValue] }
            let host = RemoteHost(config: RemoteHostConfig(id: name, name: name, command: "fixture"), cacheDirectory: nil,
                                  baseSettings: { mac.state.settings }, connector: { _ in
                let pipe = MemoryPipe(); Task { @MainActor in service.serve(pipe.host, caller: .human(via: "test")) }
                return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
            })
            hosts.append(host); servers.append(c); services.append(service); host.start()
        }
        defer { hosts.forEach { $0.stop() }; withExtendedLifetime(services) {} }
        mac.remoteHosts = { hosts }
        try await wait { hosts[0].agyModelCatalog.count == 3 && hosts[1].agyModelCatalog.count == 3 && hosts[2].hello != nil }
        XCTAssertTrue(hosts[0].view.availableModelChoices.isEmpty)
        let rows = mac.modelSettingsRows(provider: .agy)
        XCTAssertEqual(rows.count, 5)
        let extra = try XCTUnwrap(rows.first { $0.hostID == "one" && $0.capability.model == "helium" })
        XCTAssertEqual(extra.capability.efforts, ["medium"])
        mac.setModelAllowed(extra, enabled: true)
        mac.setModelAllowed(try XCTUnwrap(rows.first { $0.hostID == nil }), enabled: true)
        mac.state.settings.defaultModel = low
        for h in hosts { h.syncModelSettings(mac.state.settings.modelsForRemoteHost(h.config.id)) }
        try await wait { hosts[0].view.availableModelChoices.count == 2 && hosts[1].view.availableModelChoices == [low] && servers[2].state.settings.clientModels != nil }
        XCTAssertTrue(hosts[0].view.canStartWork(provider: .agy))
        XCTAssertEqual(try hosts[0].view.resolveModel(nil), low)
        XCTAssertEqual(try servers[0].resolveModel(nil), low)
        XCTAssertNil(servers[2].state.settings.clientModels?.enabledAgy)
        XCTAssertNil(servers[2].state.settings.clientModels?.defaultModel)
        XCTAssertTrue(hosts[2].agyModelCatalog.isEmpty)
        XCTAssertThrowsError(try hosts[2].createGoal(title: "Old", detail: "", projectIDs: [], workState: .agent, humanAction: "", modelChoice: low, newProject: false, consumingDraft: nil, id: nil))
        mac.setModelAllowed(extra, enabled: false)
        hosts[0].syncModelSettings(mac.state.settings.modelsForRemoteHost("one"))
        try await wait { hosts[0].view.availableModelChoices == [low] }
        servers[0].state.settings.modelCatalog = local
        try servers[0].persist()
        try await wait { hosts[0].agyModelCatalog.count == 1 }
        let old = try HostJSON.decoder().decode(HostAPI.ModelSettings.self, from: Data(#"{"disabled":[]}"#.utf8))
        XCTAssertNil(old.enabledAgy)
        servers[0].state.settings.allowedModels = [low]
        _ = try services[0].setModels(old)
        XCTAssertEqual(servers[0].availableModelChoices, [low])
    }

    func testVisibleGridTracksPartialUpdatesAndErasesInsteadOfReplayingScrollback() {
        var stream = TerminalStream()
        stream.grid = AgyTerminalGrid(columns: 80, rows: 10)
        for byte in "\u{1b}[?1049h\u{1b}[2J\u{1b}[4;1H──────\r\n> \r\n──────".utf8 { stream.feed([byte]) }
        XCTAssertEqual(AgyInput.hasDraft(stream.grid!.text), false)
        stream.feed("\u{1b}[5;3H\u{1b}[32m草稿\u{1b}[0m".utf8)
        XCTAssertEqual(AgyInput.hasDraft(stream.grid!.text), true)
        stream.feed("\u{1b}[5;3H\u{1b}[K".utf8)
        XCTAssertEqual(AgyInput.hasDraft(stream.grid!.text), false)
        stream.feed("\u{1b}[?1049l".utf8)
        XCTAssertNil(AgyInput.hasDraft(stream.grid!.text))
    }

    #if os(Linux)
    func testLinuxPTYWithBundledHelperGlobalHooksAndMCP() async throws {
        let f = try HibernationFixture(), c = f.c, id = f.worker
        let backend = PTYTerminalBackend(model: c)
        defer { backend.stopAll(); c.claudeTransport?.stop(); f.tearDown() }
        let cli = f.root.appendingPathComponent("agy")
        let config = f.root.appendingPathComponent(".gemini/config")
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("ymuxd")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))
        try Self.standIn.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        c.agyHelper = helper; c.agyConfigDirectory = config
        c.terminals = backend; c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": f.root.path]
        c.state.settings.agyExecutable = cli.path
        let catalog = try AgyCatalog.load(executable: cli.path, environment: c.terminalEnvironment!)
        c.state.settings.modelCatalog = catalog; c.state.settings.allowedModels = catalog[0].choices
        c.state.sessions[f.index(id)].modelChoice = catalog[0].choices[0]
        c.state.sessions[f.index(id)].threadID = "agy-new-" + id
        let service = HostService(model: c, ymuxVersion: "test")
        try await c.ensureTerminalCLI(id)
        let p = HostAPI.SessionPrompt(goalID: f.goal, sessionID: id, text: "hello", requestID: UUID().uuidString)
        let result = try await service.sessionPrompt(p)
        XCTAssertEqual(result.outcome, "started")
        try await wait { c.view.session(id)?.latestOutput == "ok-515" }
        XCTAssertEqual(c.view.session(id)?.reportedTurnStatus, "completed")
        XCTAssertNotNil(UUID(uuidString: c.view.session(id)!.threadID))
        try await wait { AgyInput.hasDraft(backend.activeScreenText(id) ?? "") == true }
        do { _ = try await c.promptSession(id, text: "another"); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("draft")) }
        try backend.writeAgyInput(id, text: "\u{1b}")
        try await wait { AgyInput.hasDraft(backend.activeScreenText(id) ?? "") == false }
    }

    // The fake terminal runs the installed commands verbatim against the real
    // loopback listener. It has only the fixture HOME and needs no login.
    private static let standIn = #"""
    #!/usr/bin/python3
    import json, os, pathlib, subprocess, sys, tty, uuid
    if sys.argv[1] == '--version':
        print('1.6.4'); sys.exit()
    if sys.argv[1] == 'models':
        print('gemini-helium-low\tHelium'); sys.exit()
    assert '--no-server' in sys.argv and '--conversation' not in sys.argv
    assert sys.argv[sys.argv.index('--model')+1] == 'gemini-helium-low'
    tty.setraw(0)
    root = pathlib.Path.home() / '.gemini/config'
    hooks = json.loads((root/'hooks.json').read_text())['ymux']
    server = json.loads((root/'mcp_config.json').read_text())['mcpServers']['ymux']
    settings = json.loads(sys.argv[sys.argv.index('--settings')+1])
    status = settings['statusLine']['command']
    thread = str(uuid.uuid4())
    def send(command, **args):
        return subprocess.check_output(command, shell=True, input=json.dumps(args).encode(), timeout=5)
    def hook(event, **args):
        return send(hooks[event][0]['command'], hookEventName=event, conversationId=thread, **args)
    proc = subprocess.Popen([server['command']] + server['args'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    def rpc(i, method, **params):
        print(json.dumps(dict(jsonrpc='2.0', id=i, method=method, params=params)), file=proc.stdin, flush=True)
        return json.loads(proc.stdout.readline())['result']
    rpc(1, 'initialize')
    names = [t['name'] for t in rpc(2, 'tools/list')['tools']]
    assert 'ymux_read_inbox' in names and 'ymux_start_worker' not in names
    def editor():
        print('\x1b[2J\x1b[4;1H──────\r\n> \r\n──────', end='', flush=True)
    editor()
    send(status, agent_state='idle')
    raw = b''
    while not raw.endswith(b'\r'): raw += os.read(0, 128)
    assert raw == b'\x1b[200~hello\x1b[201~\r'
    hook('PreInvocation', lastUserInput='hello')
    assert not rpc(3, 'tools/call', name='ymux_read_inbox', arguments={})['isError']
    log = pathlib.Path(thread)/'.system_generated/logs/transcript_full.jsonl'
    log.parent.mkdir(parents=True)
    log.write_text(json.dumps(dict(type='PLANNER_RESPONSE', status='DONE', content='ok-515')))
    hook('Stop', fullyIdle=True, transcriptPath=str(log.absolute()))
    send(status, conversation_id=thread, agent_state='idle')
    editor()
    print('\x1b[5;3Hdraft', end='', flush=True)
    assert os.read(0, 1) == b'\x1b'
    editor()
    os.read(0, 1)
    """#
    #endif
}
