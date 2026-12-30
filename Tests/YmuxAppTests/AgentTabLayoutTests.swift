import AppKit
import SwiftUI
import XCTest
import YmuxCore
@testable import YmuxApp

final class AgentTabLayoutTests: XCTestCase {
    @MainActor func testOverflowTabsLeaveRoomForTheFeed() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try Coordinator(directory: directory)
        var lead = Session(projectID: directory.path, title: "Lead", workspace: directory.path, manager: true)
        lead.modelChoice = ModelChoice(provider: .agy, model: "gemini-neon", effort: "high")
        let goal = Goal(managerID: lead.id, title: "Layout")
        lead.coordinatorGoalID = goal.id
        var chat = Session(projectID: directory.path, title: "Side chat", workspace: directory.path)
        chat.standalone = true
        chat.sideChatGoalID = goal.id
        model.state.goals = [goal]

        for count in [2, 5, 6, 21] {
            let workers = (0..<(count - 2)).map { index in
                var worker = Session(projectID: directory.path, title: "Regression worker \(index)", workspace: directory.path)
                worker.goalID = goal.id
                worker.parentID = lead.id
                return worker
            }
            model.state.sessions = [lead] + workers + [chat]
            model.projection.applyIfStale()
            model.ui.selectGoal(goal.id)
            model.ui.selectedID = lead.id
            XCTAssertEqual(AgentActions.tabs(model, goalID: goal.id).count, count)

            let host = NSHostingView(rootView: NextAgentInspector(model: model, terminals: TerminalPool(model: model)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 800),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }

            // Measure the actual feed viewport once the deferred timeline mounts (#525),
            // excluding the composer and the horizontal tab scroller.
            var feed: NSScrollView?
            let deadline = ContinuousClock.now + .seconds(2)
            while feed == nil, ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                let marker = WorkspaceKeyboard.descendants(host).compactMap { $0 as? AgentFeedScrollAttachView.ScrollAttachNSView }.first
                feed = marker?.enclosingScrollView
                if feed == nil { try await Task.sleep(for: .milliseconds(10)) }
            }
            let scrollView = try XCTUnwrap(feed, "\(count) tabs")
            host.layoutSubtreeIfNeeded()
            let frame = scrollView.convert(scrollView.bounds, to: host)
            let header = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
            XCTAssertLessThan(header, 120, "\(count) tabs")
            XCTAssertGreaterThan(frame.height, host.bounds.height * 0.7, "\(count) tabs")
        }
    }
}
