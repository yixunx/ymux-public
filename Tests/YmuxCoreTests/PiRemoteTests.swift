import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class PiRemoteTests: XCTestCase {
    private let pi = ModelChoice(provider: .pi, model: "moonshotai/kimi-k2.6", effort: "off")
    private func capability(_ model: String = "moonshotai/kimi-k2.6") -> ModelCapability {
        ModelCapability(provider: .pi, model: model, name: model, efforts: ["off", "low"], defaultEffort: "off", isDefault: false)
    }
    private func wait(_ f: () -> Bool) async throws {
        for _ in 0..<500 { if f() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Remote fixture did not converge")
    }
    func testCatalogQueryAndLaunchWorkWithoutMacOptIn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-query-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("pi-cli")
        let levels = jsonText(["type": "ymux_model_levels", "levels": [pi.model: ["off", "low"]]])
        let response = jsonText(["command": "get_available_models", "success": true, "data": ["models": [["provider": "moonshotai", "id": "kimi-k2.6", "reasoning": true]]]])
        let script = "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.2; else\ncat <<'YMUX_FIXTURE'\n" + levels + "\n" + response + "\nYMUX_FIXTURE\nfi\n"
        try script.write(to: cli, atomically: true, encoding: .utf8); try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let catalog = try PiCatalog.load(executable: cli.path, environment: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(catalog[0].choices, [pi, ModelChoice(provider: .pi, model: pi.model, effort: "low")])
        let c = try Coordinator(directory: root.appendingPathComponent("data")); c.state.settings.piExecutable = cli.path
        c.state.settings.modelCatalog = catalog; XCTAssertTrue(c.availableModelChoices.isEmpty)
        XCTAssertTrue(c.canStartWork(provider: .pi)); XCTAssertNil(c.providerProblem(.pi))
        var s = Session(projectID: root.path, title: "Pi", workspace: root.path); s.modelChoice = pi; s.threadID = UUID().uuidString.lowercased()
        XCTAssertTrue(try Coordinator.piArguments(executable: cli.path, session: s, extensionFile: root.appendingPathComponent("extension.ts")).contains(pi.model))
    }
    /// A CLI that ends before it reads its input fails its query; it doesn't end ymux with SIGPIPE.
    func testWritingToACLIThatEndedThrows() throws {
        let pipe = Pipe(); pipe.throwsWithoutReader()
        try pipe.fileHandleForReading.close()
        XCTAssertThrowsError(try pipe.fileHandleForWriting.write(contentsOf: Data("{}\n".utf8)))
    }
    func testHostCatalogListsDisabledPiAndExplicitChoicesEnableIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root); c.state.settings.modelCatalog = [capability()]; c.state.settings.piExecutable = "/bin/echo"
        let service = HostService(model: c, ymuxVersion: "test")
        XCTAssertTrue(service.features.contains("harness.pi"))
        let before = service.workspaceFeed.workspace(); XCTAssertEqual(before.piCatalog?.count, 2); XCTAssertTrue(before.models.isEmpty)
        _ = try service.setModels(HostAPI.ModelSettings(disabled: [], defaultModel: nil, enabledPi: [HostWorkspaceMapping.ref(pi)!]))
        XCTAssertEqual(c.availableModelChoices, [pi]); XCTAssertEqual(service.workspaceFeed.workspace().models.map(\.id), [pi.id])
        XCTAssertEqual(service.workspaceFeed.workspace().host.piInstalled, true)
        _ = try service.setModels(HostAPI.ModelSettings(disabled: [], defaultModel: nil, enabledPi: []))
        XCTAssertTrue(c.availableModelChoices.isEmpty)
        // An old client omits the field: retain the host's existing explicit allowlist.
        c.state.settings.allowedModels = [pi]
        _ = try service.setModels(HostAPI.ModelSettings(disabled: [], defaultModel: nil))
        XCTAssertEqual(c.availableModelChoices, [pi])
        service.withheldFeatures = [HostAPI.Feature.piHarness.rawValue]
        XCTAssertTrue(service.workspaceFeed.workspace().models.isEmpty); XCTAssertEqual(service.workspaceFeed.workspace().piCatalog, [])
    }
    func testRemoteOnlyPiRowsStayPerHostAndOlderHostGetsNoPiExtension() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let mac = try Coordinator(directory: root.appendingPathComponent("mac")); mac.state.settings.modelCatalog = [capability()]
        var hosts: [RemoteHost] = [], servers: [Coordinator] = [], services: [HostService] = []
        for name in ["one", "two", "old"] {
            let server = try Coordinator(directory: root.appendingPathComponent(name)); server.state.settings.modelCatalog = [capability(), capability("google/host-only")]
            let service = HostService(model: server, hostName: name, ymuxVersion: "test"); if name == "old" { service.withheldFeatures = [HostAPI.Feature.piHarness.rawValue] }
            let host = RemoteHost(config: RemoteHostConfig(id: name, name: name, command: "fixture"), cacheDirectory: nil, baseSettings: { mac.state.settings }, connector: { _ in
                let pipe = MemoryPipe(); Task { @MainActor in service.serve(pipe.host, caller: .human(via: "test")) }
                return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
            })
            hosts.append(host); servers.append(server); services.append(service); host.start()
        }
        defer { hosts.forEach { $0.stop() }; withExtendedLifetime(services) {} }
        mac.remoteHosts = { hosts }
        try await wait { hosts[0].piModelCatalog.count == 4 && hosts[1].piModelCatalog.count == 4 && hosts[2].hello != nil }
        let rows = mac.modelSettingsRows(provider: .pi)
        XCTAssertEqual(rows.count, 3); XCTAssertEqual(rows.filter { $0.hostID != nil }.map(\.hostID), ["one", "two"])
        let row = rows.first { $0.hostID == "one" }!; mac.setModelAllowed(row, enabled: true)
        XCTAssertTrue(mac.state.settings.modelsForRemoteHost("one").enabledPi!.contains { $0.model == "google/host-only" })
        XCTAssertFalse(mac.state.settings.modelsForRemoteHost("two").enabledPi!.contains { $0.model == "google/host-only" })
        let local = rows.first { $0.hostID == nil }!; mac.setModelAllowed(local, enabled: true, choice: pi)
        for h in hosts { h.syncModelSettings(mac.state.settings.modelsForRemoteHost(h.config.id)) }
        try await wait { servers[0].availableModelChoices.count == 3 && servers[1].availableModelChoices == [self.pi] }
        XCTAssertNil(servers[2].state.settings.clientModels?.enabledPi); XCTAssertTrue(hosts[2].piModelCatalog.isEmpty)
        XCTAssertFalse(servers[2].state.settings.clientModels?.disabled.contains { $0.provider == .pi } == true)
        XCTAssertThrowsError(try hosts[2].createGoal(title: "Unsupported", detail: "", projectIDs: [], workState: .agent, humanAction: "", modelChoice: pi, newProject: false, consumingDraft: nil, id: nil)) { XCTAssertTrue($0.localizedDescription.contains("Update ymux")) }
    }
}

extension PiRemoteTests {
    func testPiSessionDirectorySettingsAndEnvironmentPrecedence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = root.appendingPathComponent("agent"), cwd = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd.appendingPathComponent(".pi"), withIntermediateDirectories: true)
        try Data(#"{"sessionDir":"~/global-pi-sessions"}"#.utf8).write(to: agent.appendingPathComponent("settings.json"))
        let location = PiNativeSession.location(environment: ["PI_CODING_AGENT_DIR": agent.path], home: root.path)
        XCTAssertEqual(location.folder(cwd: cwd.path).path, root.appendingPathComponent("global-pi-sessions").path)
        try Data(#"{"sessionDir":"../project-sessions"}"#.utf8).write(to: cwd.appendingPathComponent(".pi/settings.json"))
        XCTAssertEqual(location.folder(cwd: cwd.path).path, URL(fileURLWithPath: GoalMoveGit.realPath(cwd.path)).deletingLastPathComponent().appendingPathComponent("project-sessions").path)
        let override = PiNativeSession.location(environment: ["PI_CODING_AGENT_DIR": agent.path, "PI_CODING_AGENT_SESSION_DIR": root.appendingPathComponent("override").path])
        XCTAssertEqual(override.folder(cwd: cwd.path).path, root.appendingPathComponent("override").path)
    }
    func testOldWireOmissionsAndNewAdditivePiFieldsDecode() throws {
        let old = Data(#"{"disabled":[],"defaultModel":null}"#.utf8)
        XCTAssertNil(try HostJSON.decoder().decode(HostAPI.ModelSettings.self, from: old).enabledPi)
        let new = HostAPI.ModelSettings(disabled: [], defaultModel: nil, enabledPi: [HostWorkspaceMapping.ref(pi)!])
        let encoded = try HostJSON.encoder().encode(new)
        struct OldSettings: Decodable { var disabled: [HostAPI.ModelRef]; var defaultModel: HostAPI.ModelRef? }
        XCTAssertTrue(try HostJSON.decoder().decode(OldSettings.self, from: encoded).disabled.isEmpty)
        XCTAssertEqual(try HostJSON.decoder().decode(HostAPI.ModelSettings.self, from: encoded).enabledPi?.first?.provider, "pi")
    }
}
