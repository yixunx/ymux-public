import AppKit
import SwiftUI
import XCTest
@testable import YmuxCore
@testable import YmuxApp

final class SettingsRefreshTests: XCTestCase {
    @MainActor func testModelsIgnoresSessionContextButTracksCatalogAndSettingChanges() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        defer { model.flushSaves() }
        model.state.settings.projectRoot = root.path
        model.state.sessions = [Session(projectID: root.path, title: "Worker", workspace: root.path, manager: false)]
        let capability = ModelCapability(provider: .pi, model: "example", name: "Example", efforts: ["low"], defaultEffort: "low", isDefault: true)
        model.state.settings.modelCatalog = [capability]
        model.state.settings.allowedModels = []

        // The Pi page asks for remote catalogs when it builds its rows. Count real
        // lookups in an offscreen Settings window, without a timing threshold.
        let remote = RemoteHost(config: RemoteHostConfig(name: "Test", command: "unused"), cacheDirectory: nil,
                                baseSettings: { YmuxCore.Settings() }, connector: { _ in throw YmuxError.message("Offline") })
        var lookups = 0
        model.remoteHosts = { lookups += 1; return [remote] }
        let selection = SettingsSelection()
        selection.tab = .models
        selection.modelProvider = .pi
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 790, height: 900),
                              styleMask: .titled, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: NextSettingsView(model: model, selection: selection))
        host.sizingOptions = [.minSize]
        window.contentView = host
        func layout() -> Int {
            model.tracking.publish()
            host.layoutSubtreeIfNeeded()
            defer { lookups = 0 }
            return lookups
        }
        XCTAssertGreaterThan(layout(), 0)
        model.setContext(0, tokens: 40_000)
        XCTAssertEqual(layout(), 0)
        model.state.settings.allowedModels = capability.choices
        XCTAssertGreaterThan(layout(), 0)
        var goal = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: Date()))
        goal.modelChoice = ModelChoice(provider: .pi, model: "missing", effort: "low")
        model.state.scheduledGoals = [goal]
        XCTAssertGreaterThan(layout(), 0, "Models shows warnings for scheduled goals")
        remote.modelCatalogChanges.send()
        XCTAssertGreaterThan(layout(), 0, "A remote Pi catalog can change without a local settings change")

        selection.modelProvider = .agy
        model.agyHelper = URL(fileURLWithPath: "/bin/sh")
        model.state.settings.agyExecutable = root.appendingPathComponent("missing").path
        XCTAssertGreaterThan(layout(), 0)
        XCTAssertEqual(model.view.host.agyProblem, model.providerProblem(.agy))
        XCTAssertNotNil(model.view.host.agyProblem)
        model.setContext(0, tokens: 41_000)
        XCTAssertEqual(layout(), 0, "The empty Antigravity tab ignores session updates")
        model.state.settings.agyExecutable = "/bin/sh"
        XCTAssertGreaterThan(layout(), 0)
        XCTAssertEqual(model.view.agyExecutable, "/bin/sh")
        XCTAssertNil(model.view.host.agyProblem)
        model.state.settings.modelCatalog = [ModelCapability(provider: .agy, model: "example", name: "Example", efforts: ["low"], defaultEffort: "low", isDefault: false)]
        XCTAssertGreaterThan(layout(), 0)
        model.setContext(0, tokens: 42_000)
        XCTAssertEqual(layout(), 0, "Antigravity rows ignore session updates")
    }
}
