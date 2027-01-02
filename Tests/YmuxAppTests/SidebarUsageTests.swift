import XCTest
import Combine
import SwiftUI
import Observation
import YmuxProtocol
@testable import YmuxCore
@testable import YmuxApp

@MainActor final class SidebarUsageTests: XCTestCase {
    private func limits(_ remaining: Int? = nil, refreshing: Bool = false, error: Bool = false) -> HostAPI.UsageLimits {
        var codex = HostAPI.UsageLimits.Provider(id: "codex", name: "Codex")
        if let remaining { codex.windows = [.init(label: "5h", remainingPercent: remaining)] }
        codex.refreshing = refreshing
        var claude = HostAPI.UsageLimits.Provider(id: "claude", name: "Claude Code")
        if error { claude.error = "Trust this folder" }
        return .init(providers: [codex, claude])
    }

    private func host(_ name: String, _ limits: HostAPI.UsageLimits) -> SidebarUsage.Host {
        .init(id: name == "This Mac" ? .local : .remote(name), name: name, limits: limits, refresh: {})
    }

    func testReadingsAndWarningsAcrossHosts() {
        let usage = SidebarUsage()
        XCTAssertFalse(usage.visible)
        usage.update([host("This Mac", limits())])
        XCTAssertEqual(usage.display(nil).value, "—")
        XCTAssertTrue(usage.visible)
        let checking = host("Build", limits(refreshing: true))
        usage.update([host("This Mac", limits()), checking])
        XCTAssertEqual(usage.display(nil).value, "…")
        usage.update([host("This Mac", limits(89, error: true)), checking])
        XCTAssertEqual(usage.display(nil).value, "89%")
        XCTAssertTrue(usage.display(nil).needsAttention)
        XCTAssertEqual(usage.description, "This Mac: 89% left · Error: Claude Code\nBuild: Checking…")
        usage.update([host("This Mac", limits(89, error: true)), host("Build", limits(74))])
        XCTAssertEqual(usage.display(nil).value, "74%")
        XCTAssertTrue(usage.display(nil).needsAttention, "An error on a different host still matters")
        for percent in [100, 11, 10, 0] {
            usage.update([host("This Mac", limits(percent, refreshing: true))])
            XCTAssertEqual(usage.display(nil).value, "\(percent)%")
            XCTAssertEqual(usage.display(nil).needsAttention, percent <= 10)
        }
        usage.update([])
        XCTAssertFalse(usage.visible)
        XCTAssertNil(usage.selection(.local))
    }

    func testLowestTiesUseHostThenProviderThenWindowOrder() {
        let usage = SidebarUsage()
        usage.update([host("This Mac", limits(refreshing: true, error: true))])
        XCTAssertNil(usage.display(nil).provider)
        XCTAssertTrue(usage.display(nil).needsAttention)
        var sample = limits(17)
        sample.providers[0].windows.append(.init(label: "Weekly", remainingPercent: 17))
        sample.providers[1].windows = [.init(label: "Weekly", remainingPercent: 17)]
        usage.update([host("This Mac", sample), host("Build", limits(17))])
        XCTAssertEqual(usage.display(nil).limit, .init(provider: "codex", label: "5h"))
        XCTAssertEqual(usage.display(nil).provider, .codex)
        sample.providers.reverse()
        usage.update([host("This Mac", sample), host("Build", limits(17))])
        XCTAssertEqual(usage.display(nil).provider, .claude)
        XCTAssertEqual(usage.display(nil).host?.id, .local)
    }

    func testPinnedWindowMatchesGroupAndOnlyWarnsForItsOwnProvider() {
        let usage = SidebarUsage()
        let pin = UsageToolbarSelection(provider: "agy", group: "Gemini Models", label: "Weekly")
        usage.update([host("This Mac", limits(5, refreshing: true, error: true))])
        XCTAssertEqual(usage.display(pin).provider, .agy)
        XCTAssertEqual(usage.display(pin).value, "—")
        XCTAssertFalse(usage.display(pin).needsAttention)
        var agy = HostAPI.UsageLimits.Provider(id: "agy", name: "Antigravity")
        agy.windows = [.init(group: "Other", label: "Weekly", remainingPercent: 4),
                       .init(group: pin.group, label: "5h", remainingPercent: 20)]
        func update() {
            var sample = limits(9, refreshing: true, error: true)
            sample.providers.append(agy)
            usage.update([host("This Mac", sample), host("Build", limits(1))])
        }
        update()
        XCTAssertEqual(usage.display(pin).value, "—")
        XCTAssertEqual(usage.display(pin).provider, .agy)
        XCTAssertFalse(usage.display(pin).needsAttention)
        agy.refreshing = true
        update()
        XCTAssertEqual(usage.display(pin).value, "…")
        XCTAssertEqual(usage.display(pin).provider, .agy)
        agy.refreshing = false
        agy.error = "Offline"
        update()
        XCTAssertEqual(usage.display(pin).provider, .agy)
        XCTAssertTrue(usage.display(pin).needsAttention)
        agy.windows.append(.init(group: pin.group, label: "Weekly", remainingPercent: 99))
        update()
        XCTAssertEqual(usage.display(pin).value, "99%")
        XCTAssertTrue(usage.display(pin).needsAttention)
        agy.error = nil
        update()
        XCTAssertFalse(usage.display(pin).needsAttention)
        XCTAssertEqual(usage.selection(nil, pin: pin)?.id, .local)
        XCTAssertEqual(usage.selection(.remote("Build"), pin: pin)?.id, .remote("Build"))
        agy.windows[2].remainingPercent = 10
        update()
        XCTAssertTrue(usage.display(pin).needsAttention)
    }

    func testRemotePinSurvivesDisconnectAndFollowsReconnect() {
        let usage = SidebarUsage()
        let pin = UsageToolbarSelection(hostID: "Build", provider: "codex", label: "5h")
        let local = host("This Mac", limits(8))
        let remote = host("Build", limits(89))
        usage.update([local, remote])
        XCTAssertEqual(usage.selection(nil, pin: pin)?.id, .remote("Build"))
        XCTAssertEqual(usage.display(pin).value, "89%")
        XCTAssertFalse(usage.display(pin).needsAttention)
        usage.update([local])
        XCTAssertTrue(usage.display(pin).fallingBack)
        XCTAssertEqual(usage.display(pin).value, "8%")
        XCTAssertTrue(usage.display(pin).needsAttention)
        XCTAssertEqual(usage.selection(.remote("Build"), pin: pin)?.id, .local)
        usage.update([local, remote])
        XCTAssertFalse(usage.display(pin).fallingBack)
        XCTAssertEqual(usage.display(pin).limit, pin)
        XCTAssertEqual(usage.display(pin).value, "89%")
    }

    func testToolbarPreferenceRoundTripAndInvalidValues() {
        let local = UsageToolbarSelection(provider: "codex", label: "5h")
        XCTAssertEqual(local.stored, #"{"label":"5h","provider":"codex"}"#)
        XCTAssertEqual(UsageToolbarSelection.read(local.stored), local)
        let pin = UsageToolbarSelection(hostID: "Build", provider: "agy", group: "Gemini Models", label: "Weekly")
        XCTAssertEqual(UsageToolbarSelection.read(pin.stored), pin)
        for invalid: String? in [nil, "", "bad", "{}", #"{"provider":"codex"}"#, #"{"provider":"pi","label":"5h"}"#,
                                #"{"provider":"codex","label":""}"#, #"{"provider":"codex","label":"5h","group":3}"#,
                                #"{"provider":"claude","label":"5h","hostID":" "}"#] {
            XCTAssertNil(UsageToolbarSelection.read(invalid))
        }
    }

    func testSelectionFollowsIdentityUntilHostLeaves() {
        let usage = SidebarUsage()
        usage.update([host("This Mac", limits()), host("Build", limits())])
        XCTAssertEqual(usage.selection(nil)?.id, .local)
        usage.update([host("This Mac", limits()), host("Build", limits(8)), host("Lab", limits(8))])
        let selected = usage.selection(nil)?.id
        XCTAssertEqual(selected, .remote("Build"))
        usage.update([host("This Mac", limits(2)), host("Build", limits(43))])
        XCTAssertEqual(usage.selection(selected)?.limits.minimum, 43)
        usage.update([host("This Mac", limits(2))])
        XCTAssertEqual(usage.selection(selected)?.id, .local)
    }

    func testCompactButtonKeepsItsWidthWhileRefreshingAndAt100Percent() {
        _ = NSApplication.shared
        let usage = SidebarUsage()
        for limits in [limits(refreshing: true), limits(), limits(0), limits(89, error: true), limits(100)] {
            usage.update([host("This Mac", limits)])
            let button = UsageToolbarButton(usage: usage, compact: true).buttonStyle(.plain).controlSize(.small)
            let size = NSHostingView(rootView: button).fittingSize
            XCTAssertLessThanOrEqual(size.width, 40, usage.display(nil).value)
            XCTAssertGreaterThanOrEqual(size.height, 24, usage.display(nil).value)
        }
    }

    func testCompactLabelFitsBeforeApplyingButtonFrameForEveryProvider() throws {
        _ = NSApplication.shared
        let usage = SidebarUsage()
        let suite = "usage-button-\(UUID())", store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        for agent in [AgentProvider.codex, .claude, .agy] {
            let pin = UsageToolbarSelection(provider: agent.rawValue, label: "Weekly")
            store.set(pin.stored, forKey: MacAppearance.usageToolbar)
            let readings: [(Int?, Bool)] = [(nil, true), (nil, false), (0, false), (89, false), (100, false)]
            for (value, refreshing) in readings {
                var provider = HostAPI.UsageLimits.Provider(id: agent.rawValue, name: agent.title)
                if let value { provider.windows = [.init(label: pin.label, remainingPercent: value)] }
                provider.refreshing = refreshing
                usage.update([host("This Mac", .init(providers: [provider]))])
                let display = usage.display(pin)
                XCTAssertEqual(display.provider, agent)
                let label = UsageToolbarLabel(display: display, compact: true).controlSize(.small)
                XCTAssertLessThanOrEqual(NSHostingView(rootView: label).fittingSize.width, 40, "\(agent) \(display.value)")
                let button = UsageToolbarButton(usage: usage, compact: true).buttonStyle(.plain)
                    .controlSize(.small).defaultAppStorage(store)
                let size = NSHostingView(rootView: button).fittingSize
                XCTAssertLessThanOrEqual(size.width, 40)
                XCTAssertGreaterThanOrEqual(size.height, 24)
            }
        }
    }

    func testRefreshUsesOnlySelectedHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try Coordinator(directory: root.appendingPathComponent("local"))
        let server = try Coordinator(directory: root.appendingPathComponent("remote"))
        local.state.settings.showUsageLimits = true
        server.state.settings.showUsageLimits = true
        local.usageProbeOverride = { _ in [.init(label: "5h", remainingPercent: 89)] }
        server.usageProbeOverride = { _ in [.init(label: "5h", remainingPercent: 23)] }
        let service = HostService(model: server, hostName: "Build", ymuxVersion: "test")
        let remote = RemoteHost(config: .init(id: "build", name: "Build", command: "unused"), cacheDirectory: nil,
                                baseSettings: { Settings() }, connector: { _ in
            MainActor.assumeIsolated {
                let pipe = MemoryPipe()
                service.serve(pipe.host, caller: .human(via: "test"))
                return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
            }
        })
        let usage = SidebarUsage()
        let subscription = SidebarUsage.changes(local: local, remotes: [remote]).sink { usage.update($0) }
        remote.start()
        defer { subscription.cancel(); remote.stop() }
        for _ in 0..<100 where usage.hosts.count < 2 { try await Task.sleep(for: .milliseconds(30)) }
        let build = try XCTUnwrap(usage.selection(.remote("build")))
        XCTAssertEqual(build.id, .remote("build"))
        try await build.refresh()
        for _ in 0..<100 where usage.minimum == nil { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(usage.minimum, 23)
        XCTAssertNil(local.usageLimits?.minimum)
        let mac = try XCTUnwrap(usage.selection(.local))
        try await mac.refresh()
        for _ in 0..<100 where local.usageLimits?.minimum == nil { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(local.usageLimits?.minimum, 89)
        XCTAssertEqual(usage.minimum, 23)
    }

    func testSubscriptionFiltersHostsAndIgnoresUnrelatedChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try Coordinator(directory: directory)
        model.state.settings.showUsageLimits = true
        func remote(_ name: String) -> RemoteHost {
            RemoteHost(config: .init(id: name, name: name, command: "unused"), cacheDirectory: nil,
                       baseSettings: { Settings() }, connector: { _ in throw YmuxError.message("Offline") })
        }
        let lab = remote("Lab"), build = remote("Build")
        var status = build.status.value
        status.hello = .init(protocol: 2, hostName: "Test", ymuxVersion: "1", hostID: "test", instanceID: "1", revision: 1)
        status.usageLimits = limits(94)
        status.link = .connected
        build.status.update(status)
        let usage = SidebarUsage()
        var emissions = 0
        let subscription = SidebarUsage.changes(local: model, remotes: [lab, build]).sink {
            usage.update($0)
            emissions += 1
        }
        defer { subscription.cancel() }
        XCTAssertEqual(usage.hosts.map(\.id), [.local], "Immediately visible, unsupported host excluded")
        model.state.settings.projectRoot = directory.path
        status.hello?.features = [HostAPI.Feature.usageLimits.rawValue]
        status.link = .offline(reason: nil)
        lab.status.update(status)
        XCTAssertEqual(emissions, 1, "No events for session settings or offline readings")
        status.link = .connected
        build.status.update(status)
        status.usageLimits = limits(42)
        lab.status.update(status)
        XCTAssertEqual(usage.hosts.map(\.name), ["This Mac", "Lab", "Build"])
        model.state.settings.showUsageLimits = false
        XCTAssertEqual(usage.hosts.map(\.name), ["Lab", "Build"])
        withObservationTracking { _ = usage.visible } onChange: { XCTFail("A reading changed sidebar visibility") }
        status.usageLimits = limits(23, error: true)
        lab.status.update(status)
        XCTAssertEqual(usage.display(nil).value, "23%")
        status.link = .connecting
        lab.status.update(status)
        XCTAssertEqual(usage.display(nil).value, "94%")
    }
}
