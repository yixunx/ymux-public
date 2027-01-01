import AppKit
import SwiftUI
import XCTest
@testable import YmuxCore
@testable import YmuxApp

final class NewGoalSideGoalDetachTests: XCTestCase {
    @MainActor func testNewGoalPageShowsDetachButtonAndDetachesImmediately() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("demo-app")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let model = try Coordinator(directory: root.appendingPathComponent("data"))
        model.projects = [Project(name: "demo-app", path: project.path, workspaces: [project.path])]
        let manager = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: false)
        var source = Goal(managerID: manager.id, title: "Sample source goal")
        source.projectIDs = [project.path]
        model.state.sessions = [manager]
        model.state.goals = [source]
        model.projection.applyIfStale()

        try model.ui.openNewSideGoal(from: source.id, projectIDs: model.goalProjectIDs(source))
        XCTAssertEqual(model.newGoalDraft().spunOffFrom, source.id)

        let workspace = WorkspaceWindow(primary: false)
        // Main New Goal page instantiates NewGoalHostChooser without an Inbox-specific detach callback.
        let view = NewGoalHostChooser(local: model, draftUI: model.ui, onCreated: { _ in })
            .background(WorkspaceTheme.solarizedDark.backgroundColor)
            .environment(\.workspaceTheme, .solarizedDark)
            .environment(\.workspaceWindow, workspace)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }

        func findElement(id target: String) -> AnyObject? {
            var found: AnyObject?
            func visit(_ node: Any) {
                guard found == nil else { return }
                let object = node as AnyObject
                if (object.accessibilityIdentifier?() ?? nil) == target { found = object; return }
                for child in (object.accessibilityChildren?() ?? nil) ?? [] { visit(child) }
            }
            visit(host)
            return found
        }

        var detachButton: AnyObject?
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if let button = findElement(id: "new-goal-detach") { detachButton = button; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let button = try XCTUnwrap(detachButton, "Main New Goal page should expose the × detach button for a side-goal draft")

        // Pressing × detaches the side goal and immediately removes the banner on the main New Goal page.
        _ = button.accessibilityPerformPress?()
        for _ in 0..<40 {
            model.tracking.publish()
            host.layoutSubtreeIfNeeded()
            if model.newGoalDraft().spunOffFrom == nil && findElement(id: "new-goal-detach") == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(model.newGoalDraft().spunOffFrom)
        XCTAssertNil(findElement(id: "new-goal-detach"), "Side-goal banner should disappear immediately after clicking ×")

        // Even if the origin goal was deleted, the banner and × detach button still appear and work.
        try model.ui.startNewSideGoal(from: "missing-goal-id", projectIDs: [project.path])
        for _ in 0..<40 {
            model.tracking.publish()
            host.layoutSubtreeIfNeeded()
            if findElement(id: "new-goal-detach") != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(findElement(id: "new-goal-detach"), "Missing origin goal should still offer × detach")

        // Discarding the draft also immediately removes the side-goal banner.
        try model.discardNewGoalDraft()
        for _ in 0..<40 {
            model.tracking.publish()
            host.layoutSubtreeIfNeeded()
            if findElement(id: "new-goal-detach") == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(findElement(id: "new-goal-detach"), "Discarding the draft should immediately clear the side-goal banner")
    }
}
