import XCTest
import YmuxProtocol
@testable import YmuxCore

@MainActor final class AgyRemoteTests: XCTestCase {
    private func wait(_ f: () -> Bool) async throws {
        for _ in 0..<500 { if f() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Antigravity remote fixture did not converge")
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
            c.state.settings.agyExecutable = "/bin/sh"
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

    func testRemoteACPFeedStreamingAndNativeApprovalOverHostAPI() async throws {
        let f = try HibernationFixture(), c = f.c, id = f.worker
        defer { c.stopAllAgyACPSessions(); c.claudeTransport?.stop(); f.tearDown() }
        let cli = try AgyACPTests.writeMockACP(in: f.root)
        c.state.settings.agyExecutable = cli.path
        c.agySettingsURL = f.root.appendingPathComponent("settings.json")
        c.agyConfigDirectory = f.root.appendingPathComponent("config")
        c.agyMCPDirectory = f.root.appendingPathComponent("mcp")
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin", "HOME": f.root.path]
        let choice = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
        c.state.settings.modelCatalog = [ModelCapability(provider: .agy, model: "gemini-helium", name: "Helium", efforts: ["low"], defaultEffort: "low", isDefault: false)]
        c.state.settings.allowedModels = [choice]
        c.state.sessions[f.index(id)].modelChoice = choice
        c.state.sessions[f.index(id)].threadID = "agy-new-" + id
        try c.persist()

        let service = HostService(model: c, hostName: "remote-box", ymuxVersion: "test")
        let remote = RemoteHost(config: RemoteHostConfig(id: "r1", name: "remote-box", command: "fixture"), cacheDirectory: nil,
                                baseSettings: { Settings() }, connector: { _ in
            let pipe = MemoryPipe()
            Task { @MainActor in service.serve(pipe.host, caller: .human(via: "test")) }
            return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
        })
        defer { remote.stop() }
        remote.start()
        try await wait { remote.link == .connected && remote.hello?.supports(.agyACP) == true }

        // Initial session.feed load connects ACP on the remote host.
        await remote.loadSessionFeed(id)
        try await wait { c.agyACPSessions[id]?.connected == true }

        // Prompt over RemoteHost triggers an approval request and streams steps + feed updates to remote.liveOutput.
        _ = try await remote.promptSession(id, text: "APPROVAL_ONCE", steers: true)
        try await wait {
            remote.view.attention.contains(where: { $0.sessionID == id && $0.method == "agy/requestPermission" })
                && !remote.liveOutput.feedState(for: id).steps.isEmpty
        }

        // v1 phone goal summary also surfaces the pending approval!
        let goalSummary = try XCTUnwrap(service.goalsList().goals.first { $0.id == f.goal })
        XCTAssertEqual(goalSummary.pendingApprovals?.count, 1)
        XCTAssertEqual(goalSummary.pendingApprovals?.first?.command, "git push origin main")

        // Answer remotely through RemoteHost -> attention.answer -> ACP -> turn finishes!
        let req = try XCTUnwrap(remote.view.attention.first { $0.sessionID == id })
        try await remote.answer(req, response: ["decision": "allow_once"])
        try await wait {
            remote.view.attention.isEmpty
                && remote.liveOutput.feedState(for: id).items.contains(where: { $0.kind == .assistant && $0.text.contains("APPROVED_OK") })
        }

        _ = try await remote.promptSession(id, text: "APPROVAL_CHAINED_CASCADE", steers: true)
        try await wait { remote.view.attention.filter { $0.sessionID == id }.count == 2 }
        let chain = try XCTUnwrap(remote.view.attention.first { $0.card?.command?.contains("&&") == true })
        let patterns = try XCTUnwrap(chain.card?.suggestions.first?.patterns)
        XCTAssertEqual(patterns, ["command(git status)", "command(swift test)", "command(tail)"])
        let summary = try XCTUnwrap(service.goalsList().goals.first { $0.id == f.goal })
        XCTAssertEqual(summary.pendingApprovals?.first { $0.id == chain.id }?.suggestions?.first?.patterns, patterns)
        try await remote.answer(chain, response: ["decision": "allow_session", "rules": patterns])
        XCTAssertEqual(c.agySessionRules[id]?.map(\.pattern), patterns)
        try await wait { remote.view.attention.isEmpty && c.view.session(id)?.latestOutput.contains("CHAINED_CASCADE_BOTH_APPROVED") == true }
    }
}
