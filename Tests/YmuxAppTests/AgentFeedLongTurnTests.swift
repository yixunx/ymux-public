import AppKit
import SwiftUI
import XCTest
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

@MainActor final class AgentFeedLongTurnTests: XCTestCase {
    func testSwitchMountsViewportAndKeepsOneRailThroughStreamingAndCollapse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = try Coordinator(directory: root)
        var busy = Session(projectID: "p", title: "Checks", workspace: root.path, manager: false)
        busy.activeTurn = "turn"
        let idle = Session(projectID: "p", title: "Other", workspace: root.path, manager: false)
        let workspace = WorkspaceWindow(primary: false)
        let key = "\(ObjectIdentifier(model)):\(busy.id)"
        let output = (1...18).map { "Compiling file \($0)" }.joined(separator: "\n")
        var items = (0..<78).map { index in
            AgentFeedItem(id: "tool-\(index)", kind: .tool, text: "run_command", title: "Build \(index)",
                          toolStatus: index < 75 ? .completed : .inProgress,
                          diffOld: "return old\(index)", diffNew: "return new\(index)",
                          output: output, arguments: "swift build --target Module\(index)")
        }
        let prompt = AgentFeedItem(id: "prompt", kind: .user, text: "Run the checks")
        items.insert(prompt, at: 0)
        model.liveOutput.setFeed(items, for: busy.id)
        model.liveOutput.setFeed([prompt], for: idle.id)
        func feed(_ session: Session) -> some View {
            AgentSessionFeedView(model: model, session: session, showsComposer: false)
                .environment(\.workspaceWindow, workspace)
                .environment(\.workspaceTheme, .midnight)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingController(rootView: feed(idle))
        host.sizingOptions = []
        window.contentView = host.view
        defer { window.contentView = nil }
        func settle() async throws {
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(15))
                host.view.layoutSubtreeIfNeeded()
            }
        }
        func views<T: NSView>(_ type: T.Type) -> [T] {
            WorkspaceKeyboard.descendants(host.view).compactMap { $0 as? T }
        }
        try await settle()
        host.rootView = feed(busy)
        try await settle()
        let compact = try XCTUnwrap(views(AgentFeedScrollAttachView.ScrollAttachNSView.self).first?.enclosingScrollView)
        let height = try XCTUnwrap(compact.documentView?.frame.height)
        XCTAssertEqual(views(FeedGroupRailHitView.self).count, 1)
        XCTAssertGreaterThan(height, compact.contentView.bounds.height)
        XCTAssertLessThan(height, 78 * 40)
        XCTAssertEqual(height, compact.contentView.bounds.maxY, accuracy: 1)
        host.rootView = feed(idle)
        try await settle()

        // Stress the same group with every tool's details opened.
        workspace.feedStore.update(key) { $0.expandedIDs = Set(items.dropFirst().map(\.id)) }
        for _ in 0..<2 {
            host.rootView = feed(busy)
            try await settle()
            let scroll = try XCTUnwrap(views(AgentFeedScrollAttachView.ScrollAttachNSView.self).first?.enclosingScrollView)
            let doc = try XCTUnwrap(scroll.documentView)
            let clip = scroll.contentView
            XCTAssertGreaterThan(doc.frame.height, 10 * clip.bounds.height)
            // Every tool has a horizontal diff scroller. An eager stack would install at least 78.
            XCTAssertLessThan(views(NSScrollView.self).count, 30)
            XCTAssertGreaterThan(views(NSScrollView.self).count, 1)
            XCTAssertEqual(doc.frame.maxY, clip.bounds.maxY, accuracy: 1)
            items[items.count - 1].output! += "\nMore output"
            model.liveOutput.setFeed(items, for: busy.id)
            try await settle()
            XCTAssertEqual(doc.frame.maxY, clip.bounds.maxY, accuracy: 1)
            host.rootView = feed(idle)
            try await settle()
            XCTAssertTrue(views(FeedGroupRailHitView.self).isEmpty)
        }

        host.rootView = feed(busy)
        try await settle()
        let scroll = try XCTUnwrap(views(AgentFeedScrollAttachView.ScrollAttachNSView.self).first?.enclosingScrollView)
        let clip = scroll.contentView
        for _ in 0..<14 {
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 180))
            scroll.reflectScrolledClipView(clip)
            try await Task.sleep(for: .milliseconds(25))
            host.view.layoutSubtreeIfNeeded()
        }
        try await settle()
        let reading = clip.bounds.minY
        let controller = try XCTUnwrap(views(AgentFeedScrollAttachView.ScrollAttachNSView.self).first?.controller)
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertNotNil(controller.captureAnchor().row)
        let reply = (1...60).map { "Result \($0) passed" }.joined(separator: "\n\n")
        items.append(AgentFeedItem(id: "summary", kind: .assistant, text: reply))
        model.liveOutput.setFeed(items, for: busy.id)
        try await settle()
        XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
        let row = try XCTUnwrap(controller.captureAnchor().row)
        host.rootView = feed(idle)
        try await settle()
        XCTAssertEqual(workspace.feedStore.scrollAnchor(for: key)?.row, row)
        host.rootView = feed(busy)
        try await settle()
        XCTAssertEqual(controller.captureAnchor().row, row)
        let restoredClip = try XCTUnwrap(views(AgentFeedScrollAttachView.ScrollAttachNSView.self).first?.enclosingScrollView?.contentView)
        let rails = views(FeedGroupRailHitView.self)
        XCTAssertEqual(rails.count, 1)
        let rail = try XCTUnwrap(rails.first)
        let header = try XCTUnwrap(views(FeedGroupHeaderAnchorView.self).first)
        XCTAssertLessThan(header.convert(header.bounds, to: restoredClip).maxY, restoredClip.bounds.minY)
        for y in stride(from: 70, to: 630, by: 10) {
            XCTAssertTrue(host.view.hitTest(NSPoint(x: 21.5, y: CGFloat(y))) === rail)
        }
        let point = NSPoint(x: 21.5, y: 300)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 1,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                            clickCount: 1, pressure: 1))
        }
        func railInk() throws -> [CGFloat] {
            let view = host.view
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = CGFloat(rep.pixelsHigh) / view.bounds.height
            return try [150, 300, 450].map { y in
                let pixel = try XCTUnwrap(rep.colorAt(x: Int(21.5 * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB))
                return pixel.redComponent + pixel.greenComponent + pixel.blueComponent
            }
        }
        let normal = try railInk()
        rail.mouseEntered(with: try event(.mouseMoved))
        try await settle()
        XCTAssertTrue(host.view.hitTest(point) === rail)
        for (off, on) in zip(normal, try railInk()) {
            XCTAssertGreaterThan(abs(on - off), 0.05, "The whole visible rail should light up on hover")
        }
        rail.mouseDown(with: try event(.leftMouseDown))
        rail.mouseUp(with: try event(.leftMouseUp))
        try await settle()
        XCTAssertTrue(workspace.feedStore.state(for: key).collapsedInTurn.contains("group:tool-0"))
        XCTAssertEqual(header.convert(header.bounds, to: restoredClip).minY - restoredClip.bounds.minY, 8, accuracy: 1)
    }

    func testInspectionJumpMaterializesAnOffscreenTool() async throws {
        let items = (0..<78).map { index in
            AgentFeedItem(id: "tool-\(index)", kind: .tool, text: "run_command", toolStatus: .completed,
                          output: "All tests passed", arguments: "swift test --filter Module\(index)")
        }
        let result = FeedPresentation.build(items: items, options: .init(isActiveTurn: true))
        let block = try XCTUnwrap(result.turns.last?.blocks.last)
        let controller = AgentFeedScrollController()
        let router = AgentFeedActionRouter()
        func timeline(_ jump: FeedToolJump?) -> some View {
            FeedTimelineScroll(controller: controller, jump: jump, restore: nil) {
                FeedBlockView(block: block, events: [:], destination: jump, onInspect: { _ in }, markdown: [:],
                              fontSize: 14, theme: .midnight, highlightQuery: "", expandedIDs: [],
                              autoExpandedGroupIDs: result.activeTurnGroupIDs, autoExpandedRowIDs: result.activeTurnRowIDs,
                              isWaitingForApproval: false, reduceMotion: true, router: router, onToggle: { _ in })
                    .background(AgentFeedScrollAttachView(controller: controller))
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingController(rootView: timeline(nil))
        host.sizingOptions = []
        window.contentView = host.view
        defer { window.contentView = nil }
        func settle() async throws {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(15))
                host.view.layoutSubtreeIfNeeded()
            }
        }
        try await settle()
        let end = controller.captureAnchor()
        XCTAssertTrue(end.isPinnedToBottom)
        let jump = FeedToolJump("tool-17")
        host.rootView = timeline(jump)
        try await settle()
        let reading = controller.captureAnchor()
        XCTAssertTrue(jump.didScroll)
        XCTAssertFalse(reading.isPinnedToBottom)
        XCTAssertGreaterThan(reading.scrollOriginY, 1000)
        XCTAssertGreaterThan(reading.distanceFromBottom, 1000)
        XCTAssertNotNil(reading.row)
    }
}
