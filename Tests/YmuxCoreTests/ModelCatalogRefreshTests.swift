import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class ModelCatalogRefreshTests: XCTestCase {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var methods: [String] = []
        func record(_ line: String) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let method = json["method"] as? String else { return }
            lock.withLock { methods.append(method) }
        }
        var refreshes: Int { lock.withLock { methods.filter { $0 == "models.refresh" }.count } }
    }
    private struct Fixture {
        let server: Coordinator
        let service: HostService
        let host: RemoteHost
        let pipe: MemoryPipe
        let requests: Requests
    }
    nonisolated(unsafe) private var roots: [URL] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = [] }
    private func coordinator() throws -> Coordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-refresh-" + UUID().uuidString)
        roots.append(root)
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = root.appendingPathComponent("no-claude").path
        c.state.settings.piExecutable = root.appendingPathComponent("no-pi").path
        return c
    }
    private func piCLI(_ c: Coordinator, model: String) throws {
        let cli = c.directory.appendingPathComponent("pi-fixture")
        let levels = jsonText(["type": "ymux_model_levels", "levels": ["fixture/" + model: ["medium", "high"]]])
        let response = jsonText(["command": "get_available_models", "success": true, "data": ["models": [["provider": "fixture", "id": model, "reasoning": true]]]])
        try ("#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.2; else\nread request\ncat <<'MODELS'\n" + levels + "\n" + response + "\nMODELS\nfi\n").write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        c.state.settings.piExecutable = cli.path
    }
    private func fixture(_ mac: Coordinator, name: String, old: Bool = false, fault: MemoryPipe.Fault = .deliver) throws -> Fixture {
        let server = try coordinator(), requests = Requests()
        let service = HostService(model: server, hostName: name, ymuxVersion: "test")
        if old { service.withheldFeatures = [HostAPI.Feature.modelsRefresh.rawValue] }
        let pipe = MemoryPipe(toHost: { line, _ in
            requests.record(line)
            return line.contains("\"models.refresh\"") ? fault : .deliver
        })
        let host = RemoteHost(config: RemoteHostConfig(id: name, name: name, command: "fixture"), cacheDirectory: nil, baseSettings: { mac.state.settings }, connector: { _ in
            Task { @MainActor in service.serve(pipe.host, caller: .human(via: "test")) }
            return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
        })
        return Fixture(server: server, service: service, host: host, pipe: pipe, requests: requests)
    }
    private func wait(_ condition: () -> Bool) async throws {
        // A refresh starts the user's login shell, which gets 10 s (`ShellEnvironment.load`).
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Model refresh fixture did not converge")
    }
    func testRefreshCapabilitiesRefreshesMacAndConnectedFeatureHostsWithoutRestart() async throws {
        let mac = try coordinator(), first = try fixture(mac, name: "Coder"), second = try fixture(mac, name: "Build server")
        let fixtures = [first, second]
        fixtures.forEach { $0.host.start() }; defer { fixtures.forEach { $0.host.stop() } }
        mac.remoteHosts = { fixtures.map(\.host) }
        try await wait { fixtures.allSatisfy { $0.host.link == .connected } }
        let instances = fixtures.map { $0.host.hello?.instanceID }
        try piCLI(mac, model: "added-locally")
        for f in fixtures { try piCLI(f.server, model: "added-remotely") }
        let choice = ModelChoice(provider: .pi, model: "fixture/added-remotely", effort: "high")
        // Mac enables the new host model even though neither catalog has it yet.
        mac.state.settings.allowedModels = [choice]
        for f in fixtures { f.host.syncModelSettings(ClientModelSettings(disabled: [], defaultModel: nil, enabledPi: [choice])) }
        try await wait { fixtures.allSatisfy { $0.server.state.settings.clientModels?.enabledPi == [choice] } }
        let results = await mac.refreshModelCapabilities()
        XCTAssertEqual(results.map(\.outcome), [.refreshed, .refreshed])
        XCTAssertTrue(mac.state.settings.modelCatalog?.contains { $0.model == "fixture/added-locally" } == true)
        for (i, f) in fixtures.enumerated() {
            XCTAssertEqual(f.requests.refreshes, 1)
            XCTAssertTrue(f.server.availableModelChoices.contains(choice))
            XCTAssertEqual(f.host.hello?.instanceID, instances[i])
        }
        try await wait { fixtures.allSatisfy { $0.host.view.availableModelChoices.contains(choice) } }
    }
    func testRefreshCapabilitiesSkipsOldAndOfflineHostsAndNamesFailedHost() async throws {
        let mac = try coordinator(), healthy = try fixture(mac, name: "Healthy"), old = try fixture(mac, name: "Old Coder", old: true), offline = try fixture(mac, name: "Offline Coder"), failed = try fixture(mac, name: "Broken Coder", fault: .cut)
        let connected = [healthy, old, failed], all = [healthy, old, offline, failed]
        connected.forEach { $0.host.start() }; defer { all.forEach { $0.host.stop() } }
        mac.remoteHosts = { all.map(\.host) }
        try await wait { connected.allSatisfy { $0.host.link == .connected } }
        try piCLI(mac, model: "local-still-refreshed")
        let results = await mac.refreshModelCapabilities()
        XCTAssertEqual(results.map(\.id), all.map { $0.host.config.id })
        XCTAssertEqual(results.map(\.outcome), [.refreshed, .skipped, .skipped, .failed])
        XCTAssertTrue(results[1].message.contains("Old Coder")); XCTAssertTrue(results[1].message.contains("update ymuxd"))
        XCTAssertTrue(results[2].message.contains("Offline Coder")); XCTAssertTrue(results[2].message.contains("offline"))
        XCTAssertTrue(results[3].message.contains("Broken Coder")); XCTAssertTrue(results[3].message.contains("failed"))
        XCTAssertEqual(all.map { $0.requests.refreshes }, [1, 0, 0, 1])
        XCTAssertTrue(mac.state.settings.modelCatalog?.contains { $0.model == "fixture/local-still-refreshed" } == true)
    }
    func testRefreshCapabilitiesStartsHostRefreshesInParallelAndWaitsForAll() async throws {
        let mac = try coordinator(), first = try fixture(mac, name: "One", fault: .drop), second = try fixture(mac, name: "Two", fault: .drop)
        let fixtures = [first, second]
        fixtures.forEach { $0.host.start() }; defer { fixtures.forEach { $0.host.stop() } }
        mac.remoteHosts = { fixtures.map(\.host) }
        try await wait { fixtures.allSatisfy { $0.host.link == .connected } }
        var done = false
        let task = Task { let results = await mac.refreshModelCapabilities(); done = true; return results }
        try await wait { fixtures.allSatisfy { $0.requests.refreshes == 1 } }
        XCTAssertFalse(done)
        first.pipe.cut()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(done)
        second.pipe.cut()
        let results = await task.value
        XCTAssertEqual(results.map(\.outcome), [.failed, .failed])
    }
    func testProviderDiscoveryWarningNamesHostAndKeepsOtherProvidersAndRPCSuccessful() async throws {
        let mac = try coordinator(), f = try fixture(mac, name: "Configured host")
        f.host.start(); defer { f.host.stop() }
        try await wait { f.host.link == .connected }
        try piCLI(f.server, model: "kept")
        let initial = await f.host.refreshModels()
        XCTAssertEqual(initial.outcome, .refreshed)
        let cli = f.server.directory.appendingPathComponent("broken-claude")
        try "#!/bin/sh\nread request\nexit 1\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        f.server.state.settings.claudeExecutable = cli.path
        let warnings = try await f.host.client.refreshModelCapabilities()
        XCTAssertTrue(warnings.contains { $0.hasPrefix("Claude:") })
        XCTAssertTrue(f.server.state.settings.modelCatalog?.contains { $0.model == "fixture/kept" } == true)
        let result = await f.host.refreshModels()
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertTrue(result.message.contains("Configured host:")); XCTAssertTrue(result.message.contains("Claude:"))
    }

    func testRemoteWarningsDescribeLostPiEffortsAndModelsEnabledOnTheMac() async throws {
        let mac = try coordinator(), f = try fixture(mac, name: "Coder")
        f.host.start(); defer { f.host.stop() }
        try await wait { f.host.link == .connected }
        let flash = ModelCapability(provider: .pi, model: "fixture/flash", name: "", efforts: ["minimal", "medium", "high"], defaultEffort: "medium", isDefault: false)
        f.server.state.settings.modelCatalog = [flash]
        f.host.syncModelSettings(ClientModelSettings(disabled: [], defaultModel: nil, enabledPi: flash.choices))
        try await wait { f.server.state.settings.clientModels?.enabledPi == flash.choices }
        try piCLI(f.server, model: "flash")
        let warnings = try await f.host.client.refreshModelCapabilities()
        XCTAssertEqual(warnings, ["Pi · fixture/flash is still available. It no longer supports minimal. Remaining efforts are medium and high. No action needed."])
        XCTAssertEqual(f.server.errorMessage, warnings.first)

        f.server.state.settings.defaultModel = flash.choices[1]
        try piCLI(f.server, model: "replacement")
        let result = await f.host.refreshModels()
        XCTAssertEqual(result.message, "Coder: Models refreshed with problems: Pi · fixture/flash is no longer offered. You had enabled medium and high. The default model is set to medium. Choose a new default in Settings → Models.")
    }

    func testInstalledPiWithNoConfiguredModelsDoesNotWarn() async throws {
        let mac = try coordinator(), f = try fixture(mac, name: "No Pi login yet")
        f.host.start(); defer { f.host.stop() }
        try await wait { f.host.link == .connected }
        let cli = f.server.directory.appendingPathComponent("empty-pi")
        let script = "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.2; elif [ \"$1\" = --list-models ]; then exit 0; else\nread request\nprintf '%s\\n' '{\"type\":\"ymux_model_levels\",\"levels\":{}}' '{\"command\":\"get_available_models\",\"success\":true,\"data\":{\"models\":[]}}'\nfi\n"
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        f.server.state.settings.piExecutable = cli.path
        let warnings = try await f.host.client.refreshModelCapabilities()
        XCTAssertTrue(warnings.isEmpty)
        let result = await f.host.refreshModels()
        XCTAssertEqual(result.outcome, .refreshed)
    }

    func testPerHostRefreshDoesNotRefreshMacOrOtherHosts() async throws {
        let mac = try coordinator(), first = try fixture(mac, name: "Only this host"), second = try fixture(mac, name: "Other host")
        let fixtures = [first, second]
        fixtures.forEach { $0.host.start() }; defer { fixtures.forEach { $0.host.stop() } }
        try await wait { fixtures.allSatisfy { $0.host.link == .connected } }
        try piCLI(mac, model: "not-queried")
        let result = await first.host.refreshModels()
        XCTAssertEqual(result.outcome, .refreshed)
        XCTAssertEqual(first.requests.refreshes, 1); XCTAssertEqual(second.requests.refreshes, 0)
        XCTAssertFalse(mac.state.settings.modelCatalog?.contains { $0.model == "fixture/not-queried" } == true)
    }
}
