import AppKit
import SwiftUI
import XCTest
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

final class HarnessCueTests: XCTestCase {
    func testDistinctMarksAtEverySize() {
        for size: CGFloat in [12, 18, 24] {
            let rect = CGRect(x: 4, y: 7, width: size, height: size)
            var paths: [Path] = []
            for provider in AgentProvider.allCases {
                let path = HarnessGlyph(provider: provider).path(in: rect)
                XCTAssertFalse(path.isEmpty)
                XCTAssertTrue(rect.contains(path.cgPath.boundingBoxOfPath), provider.title)
                XCTAssertFalse(paths.contains(path), provider.title)
                paths.append(path)
            }
        }
    }

    @MainActor func testInspectorIdentifiesRunningAgentAndKeepsSideChatVisible() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try Coordinator(directory: directory)
        model.state.settings.piExecutable = directory.appendingPathComponent("offline-pi").path
        model.state.settings.agyExecutable = directory.appendingPathComponent("offline-agy").path
        var agents = AgentProvider.allCases.map { provider in
            var agent = Session(projectID: directory.path, title: "Worker \(provider.id)", workspace: directory.path)
            agent.modelChoice = ModelChoice(provider: provider, model: "long/model-name-for-narrow-panels", effort: "high")
            agent.headless = true
            agent.activeTurn = "turn"
            agent.activity = "Running"
            return agent
        }
        let goal = Goal(managerID: agents[0].id, title: "Check the narrow panel and multi-agent layout")
        agents[0].manager = true
        agents[0].coordinatorGoalID = goal.id
        for i in agents.indices.dropFirst() {
            agents[i].goalID = goal.id
            agents[i].parentID = agents[0].id
        }
        var side = Session(projectID: directory.path, title: "Side chat", workspace: directory.path)
        side.standalone = true
        side.sideChatGoalID = goal.id
        model.state.goals = [goal]
        model.state.sessions = agents + [side]
        model.projection.applyIfStale()
        model.ui.selectGoal(goal.id)
        XCTAssertEqual(AgentActions.tabs(model, goalID: goal.id).count, 5)

        let terminals = TerminalPool(model: model)
        for agent in agents {
            model.ui.selectedID = agent.id
            let host = NSHostingView(rootView: NextAgentInspector(model: model, terminals: terminals).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 700),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            let deadline = ContinuousClock.now + .seconds(2)
            var feed: NSScrollView?
            while feed == nil, ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                feed = WorkspaceKeyboard.descendants(host).compactMap { $0 as? AgentFeedScrollAttachView.ScrollAttachNSView }.first?.enclosingScrollView
                if feed == nil { try await Task.sleep(for: .milliseconds(10)) }
            }
            let timeline = try XCTUnwrap(feed)
            let editor = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? FeedComposerTextView }.first)
            XCTAssertEqual(editor.accessibilityLabel(), "Steer \(agent.provider.title)…")
            var meter = ContextMeter(used: 94000, ceiling: 400000, basis: "Input tokens")
            meter.threadID = agent.threadID
            model.liveOutput.meterChannel(for: agent.id).update(meter)
            for width: CGFloat in [300, 800] {
                window.setContentSize(NSSize(width: width, height: 700))
                host.layoutSubtreeIfNeeded()
                let frame = timeline.convert(timeline.bounds, to: host)
                XCTAssertEqual(host.bounds.width, width, accuracy: 1)
                XCTAssertLessThan(host.isFlipped ? frame.minY : host.bounds.height - frame.maxY, 110)
                let labels = accessibilityFrames(in: host)
                let reading = try XCTUnwrap(labels["94k / 400k"])
                XCTAssertGreaterThanOrEqual(reading.width, 56)
                let seal = try XCTUnwrap(labels[agent.provider.title])
                XCTAssertEqual(seal.width, 32, accuracy: 1)
                let chat = try XCTUnwrap(labels["Side chat, Codex"])
                XCTAssertTrue(window.frame.contains(chat))
                if width == 300 {
                    // In overflow the scrolling agents occupy their own AppKit viewport.
                    let tabs = try XCTUnwrap(WorkspaceKeyboard.descendants(host).compactMap { $0 as? NSScrollView }
                        .first { $0 !== timeline && !($0 is FeedComposerScrollView) })
                    let strip = tabs.accessibilityFrame()
                    XCTAssertGreaterThan(strip.width, 100)
                    XCTAssertLessThan(strip.maxX, chat.minX)
                } else {
                    for tab in agents {
                        let button = try XCTUnwrap(labels["\(model.view.agentName(tab)), \(tab.provider.title)"])
                        XCTAssertEqual(button.midY, chat.midY, accuracy: 1)
                        XCTAssertLessThan(button.maxX, chat.minX)
                    }
                }
            }
        }
    }

    @MainActor private func accessibilityFrames(in host: NSView) -> [String: NSRect] {
        var frames: [String: NSRect] = [:]
        func visit(_ element: Any) {
            let object = element as AnyObject
            if let label = object.accessibilityLabel?() {
                frames[label] = object.accessibilityFrame?()
            }
            for child in (object.accessibilityChildren?() ?? nil) ?? [] { visit(child) }
        }
        visit(host)
        return frames
    }
}
