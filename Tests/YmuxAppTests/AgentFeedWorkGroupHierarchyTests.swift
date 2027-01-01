import AppKit
import SwiftUI
import XCTest
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

final class AgentFeedWorkGroupHierarchyTests: XCTestCase {

    // MARK: - Collapsed Header Reveal Math

    func testCollapsedHeaderRevealOriginYMathFlippedAndUnflipped() {
        // Flipped: viewport shows y = 850...1450, header sits above viewport at y = 200...222.
        let flipped = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 1600,
            viewportHeight: 600,
            scrollOriginY: 850,
            topInset: 0,
            bottomInset: 0,
            isFlipped: true
        )
        XCTAssertEqual(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: 200,
                headerMaxYInClip: 222,
                metrics: flipped,
                topPadding: 8
            ) ?? -1,
            192,
            accuracy: 0.01
        )

        // Header already visible at y = 850...872 -> no scroll jump.
        XCTAssertNil(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: 850,
                headerMaxYInClip: 872,
                metrics: flipped,
                topPadding: 8
            )
        )

        // Header partially clipped above viewport top (y = 846...868) -> brings whole header into view.
        XCTAssertEqual(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: 846,
                headerMaxYInClip: 868,
                metrics: flipped,
                topPadding: 8
            ) ?? -1,
            838,
            accuracy: 0.01
        )

        // Header near top edge (y = 4...26) clamps cleanly to topOriginY (0).
        XCTAssertEqual(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: 4,
                headerMaxYInClip: 26,
                metrics: flipped,
                topPadding: 8
            ) ?? -1,
            0,
            accuracy: 0.01
        )

        // Non-scrollable document returns nil.
        let short = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 400,
            viewportHeight: 600,
            scrollOriginY: 0,
            isFlipped: true
        )
        XCTAssertNil(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: -10,
                headerMaxYInClip: 12,
                metrics: short,
                topPadding: 8
            )
        )

        // Unflipped: documentHeight = 2000, viewportHeight = 600, scrolled to y = 800 (shows 800...1400).
        // Header near top at y = 1778...1800 is above visibleTop (1400).
        let unflipped = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 2000,
            viewportHeight: 600,
            scrollOriginY: 800,
            topInset: 0,
            bottomInset: 0,
            isFlipped: false
        )
        XCTAssertEqual(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: 1778,
                headerMaxYInClip: 1800,
                metrics: unflipped,
                topPadding: 8
            ) ?? -1,
            1208,
            accuracy: 0.01
        )
        // Header already inside unflipped viewport (1200...1222 <= 1400) -> nil.
        XCTAssertNil(
            AgentFeedScrollState.collapsedHeaderRevealOriginY(
                headerMinYInClip: 1200,
                headerMaxYInClip: 1222,
                metrics: unflipped,
                topPadding: 8
            )
        )
    }

    // MARK: - Scroll Controller Collapse-Reveal Integration

    @MainActor
    func testScrollControllerRevealsCollapsedGroupHeaderOnlyWhenAboveViewport() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 600))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 460, height: 2300))
        let headerView = NSView(frame: NSRect(x: 16, y: 200, width: 426, height: 22))
        docView.addSubview(headerView)
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)

        // 1. User scrolled down to row 30 of a long group (header at y=200 is above viewport y=850...1450).
        //    After collapse, doc shrinks from 2300 to 1222 (bottomOriginY = 622), so AppKit clamping alone
        //    would leave header at y=200 still off-screen and falsely re-pin to bottom.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 850))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)

        controller.prepareRevealCollapsedHeader(headerView, topPadding: 8)
        docView.frame.size.height = 1222
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 192, accuracy: 0.5)
        XCTAssertFalse(controller.isPinnedToBottom)

        // Ensure no queued post-layout pin pulls it back down.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 192, accuracy: 0.5)
        XCTAssertFalse(controller.isPinnedToBottom)

        // 2. When header is already visible in viewport, prepareRevealCollapsedHeader must not jump scroll.
        docView.frame.size.height = 2300
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        controller.prepareRevealCollapsedHeader(headerView, topPadding: 8)
        docView.frame.size.height = 1222
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 120, accuracy: 0.5)

        // 3. When group is at the bottom of the feed so clamping already brings header into view,
        //    keep bottom-pinned state intact.
        docView.frame.size.height = 2100
        headerView.frame.origin.y = 1000
        controller.scrollToBottom(animated: false)
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1500, accuracy: 0.5)

        controller.prepareRevealCollapsedHeader(headerView, topPadding: 8)
        docView.frame.size.height = 1022
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 422, accuracy: 0.5)
        XCTAssertTrue(controller.isPinnedToBottom)

        // 4. Fallback when document height does not shrink (e.g. surfaced rows stay visible).
        docView.frame.size.height = 1600
        headerView.frame.origin.y = 200
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 600))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        controller.prepareRevealCollapsedHeader(headerView, topPadding: 8)
        RunLoop.main.run(until: Date().addingTimeInterval(0.22))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 192, accuracy: 0.5)
        XCTAssertFalse(controller.isPinnedToBottom)
    }

    // MARK: - SwiftUI Work Group Hierarchy, Guide Rail & Scroll-on-Collapse

    @MainActor
    func testWorkGroupHierarchyGeometryRailClickAndNarrowTwoLineHeader() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = try Coordinator(directory: root.appendingPathComponent("data"))
        model.state.settings.terminalFontSize = 14
        let session = Session(projectID: "p", title: "Lead", workspace: root.path, manager: false)
        let workspace = WorkspaceWindow(primary: false)
        let base = try Date("2026-12-31T22:45:12Z", strategy: .iso8601)

        // Build a realistic feed:
        // - Turn 1: user prompt + large work group (24 rows: reads, edits, commands, thought, 1 failure)
        //   + long assistant reply below it so collapsing from mid-group has content below.
        // - Turn 2: collapsed group with 2 surfaced edits (dashed rail) + standalone single work item (no rail).
        var items: [AgentFeedItem] = [
            AgentFeedItem(id: "u1", kind: .user, text: "Check why the detach button is missing on the main New Goal page.", timestamp: base)
        ]
        for i in 0..<24 {
            let ts = base.addingTimeInterval(Double(i * 6 + 3))
            if i == 0 {
                items.append(AgentFeedItem(
                    id: "g1-r\(i)", kind: .thought,
                    text: "Checking both the main New Goal screen and the Inbox panel chooser.",
                    timestamp: ts
                ))
            } else if i == 2 {
                items.append(AgentFeedItem(
                    id: "g1-r\(i)", kind: .tool, text: "Edit NextNewGoal.swift",
                    title: "Edit /workspace/ymux/Sources/YmuxApp/Next/NextNewGoal.swift",
                    toolKind: "edit", toolStatus: .completed,
                    diffOld: "NewGoalHostChooser(local: local)",
                    diffNew: "NewGoalHostChooser(local: local, detach: detach)",
                    diffPath: "/workspace/ymux/Sources/YmuxApp/Next/NextNewGoal.swift",
                    timestamp: ts
                ))
            } else if i == 5 {
                items.append(AgentFeedItem(
                    id: "g1-r\(i)", kind: .tool, text: "Run swift test",
                    title: "Run swift test --filter SideGoalTests",
                    toolKind: "bash", toolStatus: .failed,
                    output: "exit status 1\nSideGoalTests.swift:42: assertion failed",
                    timestamp: ts
                ))
            } else {
                items.append(AgentFeedItem(
                    id: "g1-r\(i)", kind: .tool, text: "Read File\(i).swift",
                    title: "Read /workspace/ymux/Sources/YmuxApp/Next/File\(i).swift",
                    toolKind: "read", toolStatus: .completed,
                    output: "line 1\nline 2\nline 3",
                    timestamp: ts
                ))
            }
        }
        let longReply = (1...24).map { "Paragraph \($0): Fixed the main New Goal page detach button and added structural change notifications so discarding a draft clears the banner immediately." }.joined(separator: "\n\n")
        items.append(AgentFeedItem(id: "a1", kind: .assistant, text: longReply, timestamp: base.addingTimeInterval(200)))

        // Turn 2: collapsed group with 2 surfaced edit rows + standalone single tool item in Turn 3.
        items.append(AgentFeedItem(id: "u2", kind: .user, text: "Apply the small follow-up edits.", timestamp: base.addingTimeInterval(300)))
        items.append(AgentFeedItem(
            id: "g2-r0", kind: .tool, text: "Read Coordinator.swift",
            title: "Read /workspace/ymux/Sources/YmuxCore/Coordinator.swift",
            toolKind: "read", toolStatus: .completed, output: "struct Coordinator {}",
            timestamp: base.addingTimeInterval(304)
        ))
        items.append(AgentFeedItem(
            id: "g2-r1", kind: .tool, text: "Edit Coordinator.swift",
            title: "Edit /workspace/ymux/Sources/YmuxCore/Coordinator.swift",
            toolKind: "edit", toolStatus: .completed,
            diffOld: "old()", diffNew: "new()",
            diffPath: "/workspace/ymux/Sources/YmuxCore/Coordinator.swift",
            timestamp: base.addingTimeInterval(309)
        ))
        items.append(AgentFeedItem(
            id: "g2-r2", kind: .tool, text: "Edit RemoteHost.swift",
            title: "Edit /workspace/ymux/Sources/YmuxCore/RemoteHost.swift",
            toolKind: "edit", toolStatus: .completed,
            diffOld: "a", diffNew: "b",
            diffPath: "/workspace/ymux/Sources/YmuxCore/RemoteHost.swift",
            timestamp: base.addingTimeInterval(315)
        ))
        items.append(AgentFeedItem(id: "a2", kind: .assistant, text: "Applied both edits.", timestamp: base.addingTimeInterval(320)))
        items.append(AgentFeedItem(id: "u3", kind: .user, text: "Check git status.", timestamp: base.addingTimeInterval(340)))
        items.append(AgentFeedItem(
            id: "single-1", kind: .tool, text: "Run git status",
            title: "Run git status -sb",
            toolKind: "bash", toolStatus: .completed, output: "## main...origin/main",
            timestamp: base.addingTimeInterval(345)
        ))
        items.append(AgentFeedItem(id: "a3", kind: .assistant, text: "Clean.", timestamp: base.addingTimeInterval(350)))

        model.liveOutput.setFeed(items, for: session.id)

        // Discover the generated group IDs via FeedPresentation.
        let presentation = FeedPresentation.build(items: items)
        let groups = presentation.turns.flatMap(\.blocks).compactMap { block -> FeedWorkGroup? in
            if case .workGroup(let g) = block { return g }
            return nil
        }
        XCTAssertEqual(groups.count, 2)
        let bigGroup = groups[0]
        let partialGroup = groups[1]
        XCTAssertFalse(partialGroup.surfacedCollapsedRows.isEmpty, "Second group should surface its 2 edits while collapsed")

        let sessionKey = "\(ObjectIdentifier(model as AnyObject)):\(session.id)"
        workspace.feedStore.update(sessionKey) { state in
            state.windowState = FeedWindowState(visibleTurns: 10, maxBlocks: 40)
            state.expandedIDs.insert(bigGroup.id)
            state.expandedIDs.insert("g1-r2")
        }

        let theme = WorkspaceTheme.monokai
        let rootView = AgentSessionFeedView(model: model, session: session, showsComposer: false)
            .environment(\.workspaceTheme, theme)
            .environment(\.workspaceWindow, workspace)
            .environment(\.accessibilityEnabled, true)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let host = NSHostingController(rootView: rootView)
        host.sizingOptions = []
        window.contentView = host.view
        defer { window.contentView = nil }

        func findScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            return view.subviews.lazy.compactMap(findScrollView).first
        }

        func findHeaderAnchor(groupID: String, in view: NSView) -> FeedGroupHeaderAnchorView? {
            if let anchor = view as? FeedGroupHeaderAnchorView, anchor.groupID == groupID { return anchor }
            return view.subviews.lazy.compactMap { findHeaderAnchor(groupID: groupID, in: $0) }.first
        }

        func pump(_ ticks: Int = 20) async throws {
            for _ in 0..<ticks {
                try await Task.sleep(for: .milliseconds(15))
                host.view.layoutSubtreeIfNeeded()
            }
        }

        // Wait for initial async feed build & layout (feed starts pinned to bottom).
        var scrollView: NSScrollView?
        for _ in 0..<80 {
            try await pump(2)
            if let sv = findScrollView(in: host.view),
               (sv.documentView?.frame.height ?? 0) > 800 {
                scrollView = sv
                break
            }
        }
        let sv = try XCTUnwrap(scrollView, "Feed ScrollView should mount with bigGroup expanded")
        let doc = try XCTUnwrap(sv.documentView)

        // Scroll to the top of Turn 1 so bigGroup's header and top rows are in view.
        sv.contentView.scroll(to: NSPoint(x: 0, y: 0))
        sv.reflectScrolledClipView(sv.contentView)
        try await pump(10)

        var headerAnchorView: FeedGroupHeaderAnchorView?
        for _ in 0..<40 {
            if let anchor = findHeaderAnchor(groupID: bigGroup.id, in: host.view), anchor.bounds.height > 0 {
                headerAnchorView = anchor
                break
            }
            try await pump(2)
        }
        let groupHeaderView = try XCTUnwrap(headerAnchorView, "Expanded bigGroup header anchor should be mounted")
        let headerInHost = groupHeaderView.convert(groupHeaderView.bounds, to: host.view)
        XCTAssertEqual(headerInHost.minX, 16, accuracy: 2, "Group header starts at gutter x=16pt")

        // Pixel-check the continuous solid guide rail at x = 21.5pt below the header chevron.
        let wideShot = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: wideShot)
        let scale = CGFloat(wideShot.pixelsHigh) / host.view.bounds.height

        func pixelColor(_ rep: NSBitmapImageRep, xPt: CGFloat, yFromTopPt: CGFloat) -> NSColor? {
            let px = Int((xPt * scale).rounded())
            let py = Int((yFromTopPt * scale).rounded())
            guard px >= 0, px < rep.pixelsWide, py >= 0, py < rep.pixelsHigh else { return nil }
            return rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)
        }

        func colorDelta(_ a: NSColor, _ b: NSColor) -> CGFloat {
            abs(a.redComponent - b.redComponent)
                + abs(a.greenComponent - b.greenComponent)
                + abs(a.blueComponent - b.blueComponent)
        }

        // Convert header top in AppKit (origin bottom-left) to bitmap top-down coordinates.
        let headerTopFromTop = host.view.bounds.height - headerInHost.maxY
        let railSampleY = headerTopFromTop + 55
        let gutterBG = try XCTUnwrap(pixelColor(wideShot, xPt: 4, yFromTopPt: railSampleY))
        let nearGutter = try XCTUnwrap(pixelColor(wideShot, xPt: 10, yFromTopPt: railSampleY))
        let railInk = try XCTUnwrap(pixelColor(wideShot, xPt: 21.5, yFromTopPt: railSampleY))
        XCTAssertLessThan(
            colorDelta(nearGutter, gutterBG),
            0.02,
            "Gutter outside the guide rail at x = 10pt should match panel background"
        )
        XCTAssertGreaterThan(
            colorDelta(railInk, gutterBG),
            0.06,
            "Solid guide rail should be painted at x = 21.5pt below the expanded group header"
        )

        // Optional screenshot capture for visual inspection when YMUX_WORKGROUP_SHOT_DIR is set.
        if let shotDir = ProcessInfo.processInfo.environment["YMUX_WORKGROUP_SHOT_DIR"], !shotDir.isEmpty {
            let outURL = URL(fileURLWithPath: shotDir)
            try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
            func savePNG(_ name: String) throws {
                host.view.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
                host.view.cacheDisplay(in: host.view.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: outURL.appendingPathComponent(name))
            }
            try savePNG("wide-monokai-expanded.png")

            // Simulate hover on the guide rail to visually verify 2pt secondaryText line + highlighted chevron.
            if let hoverRail = host.view.hitTest(NSPoint(x: 21.5, y: 400)) as? FeedGroupRailHitView {
                let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
                    with: .mouseEntered,
                    location: NSPoint(x: 21.5, y: 400),
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 10,
                    trackingNumber: 1,
                    userData: nil
                ))
                hoverRail.mouseEntered(with: enterEvent)
                try await pump(4)
                try savePNG("wide-monokai-rail-hover.png")
                let exitEvent = try XCTUnwrap(NSEvent.enterExitEvent(
                    with: .mouseExited,
                    location: NSPoint(x: 21.5, y: 400),
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 11,
                    trackingNumber: 1,
                    userData: nil
                ))
                hoverRail.mouseExited(with: exitEvent)
                try await pump(4)
            }

            // Scroll to bottom to capture collapsed group with dashed rail + standalone single work item.
            let maxY = max(0, doc.frame.height - sv.contentView.bounds.height)
            sv.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            sv.reflectScrolledClipView(sv.contentView)
            try await pump(6)
            try savePNG("wide-monokai-partial-and-single.png")

            // Narrow 300pt panel with open group (verifies 12pt indent + 2-line open header).
            window.setContentSize(NSSize(width: 300, height: 640))
            sv.contentView.scroll(to: NSPoint(x: 0, y: 0))
            sv.reflectScrolledClipView(sv.contentView)
            try await pump(8)
            try savePNG("narrow-300-monokai-expanded.png")

            // Light theme check (GitHub Light, wide 760pt).
            host.rootView = AgentSessionFeedView(model: model, session: session, showsComposer: false)
                .environment(\.workspaceTheme, .githubLight)
                .environment(\.workspaceWindow, workspace)
                .environment(\.accessibilityEnabled, true)
            window.setContentSize(NSSize(width: 760, height: 640))
            try await pump(10)
            if let lightSV = findScrollView(in: host.view) {
                lightSV.contentView.scroll(to: NSPoint(x: 0, y: 0))
                lightSV.reflectScrolledClipView(lightSV.contentView)
                try await pump(6)
            }
            try savePNG("wide-github-light-expanded.png")

            // Restore Monokai 760pt before continuing assertions.
            host.rootView = rootView
            window.setContentSize(NSSize(width: 760, height: 640))
            try await pump(10)
        }

        // Verify narrow (< 560pt) expanded header switches to 2-line layout (taller than 1-line 22pt header).
        window.setContentSize(NSSize(width: 300, height: 640))
        try await pump(10)
        let narrowSV = try XCTUnwrap(findScrollView(in: host.view))
        narrowSV.contentView.scroll(to: NSPoint(x: 0, y: 0))
        narrowSV.reflectScrolledClipView(narrowSV.contentView)
        try await pump(6)
        let narrowHeader = try XCTUnwrap(findHeaderAnchor(groupID: bigGroup.id, in: host.view))
        XCTAssertGreaterThan(narrowHeader.bounds.height, 30, "Narrow expanded group header with facts should wrap to 2 lines so summary stays legible")

        // Switch back to wide 760pt and test clicking the guide rail when header is scrolled above viewport!
        window.setContentSize(NSSize(width: 760, height: 500))
        try await pump(10)
        let activeSV = try XCTUnwrap(findScrollView(in: host.view))
        activeSV.contentView.scroll(to: NSPoint(x: 0, y: 420))
        activeSV.reflectScrolledClipView(activeSV.contentView)
        try await pump(6)
        XCTAssertTrue(workspace.feedStore.isExpanded(bigGroup.id, for: sessionKey))
        XCTAssertGreaterThan(activeSV.contentView.bounds.origin.y, 350, "Viewport should be scrolled well past bigGroup header")

        // Verify the rail hit strip spans x = 16..<33pt (width 17pt) without overlapping child rows at x >= 34pt.
        let clickPointInWindow = NSPoint(x: 21.5, y: 260)
        for railX in [16.5, 21.5, 32.5] as [CGFloat] {
            let hit = host.view.hitTest(NSPoint(x: railX, y: 260)) as? FeedGroupRailHitView
            XCTAssertEqual(hit?.groupID, bigGroup.id, "Point x=\(railX) should hit bigGroup's guide rail")
        }
        XCTAssertNil(
            host.view.hitTest(NSPoint(x: 40, y: 260)) as? FeedGroupRailHitView,
            "Child row area at x=40pt must not be intercepted by the guide rail"
        )

        // Click directly on the vertical guide rail at x = 21.5pt, vertical midpoint of the feed viewport.
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPointInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPointInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))
        let railView = try XCTUnwrap(
            host.view.hitTest(clickPointInWindow) as? FeedGroupRailHitView,
            "Hit test at guide rail center should resolve to FeedGroupRailHitView"
        )
        railView.mouseDown(with: down)
        railView.mouseUp(with: up)

        for _ in 0..<40 {
            try await pump(2)
            if !workspace.feedStore.isExpanded(bigGroup.id, for: sessionKey) { break }
        }
        XCTAssertFalse(
            workspace.feedStore.isExpanded(bigGroup.id, for: sessionKey),
            "Clicking the guide rail at x = 21.5pt should collapse the expanded work group"
        )

        // Allow collapse layout & header reveal scroll to settle.
        try await pump(12)
        let revealedHeader = try XCTUnwrap(findHeaderAnchor(groupID: bigGroup.id, in: host.view))
        let revealedRectInClip = revealedHeader.convert(revealedHeader.bounds, to: activeSV.contentView)
        let visibleTop = activeSV.contentView.bounds.minY + activeSV.contentView.contentInsets.top
        XCTAssertGreaterThanOrEqual(
            revealedRectInClip.minY,
            visibleTop - 1,
            "Collapsed group header should be brought back inside the top edge of the viewport"
        )
        XCTAssertLessThanOrEqual(
            revealedRectInClip.minY - visibleTop,
            24,
            "Collapsed group header should land near the top of the viewport (~8pt padding)"
        )

        if let shotDir = ProcessInfo.processInfo.environment["YMUX_WORKGROUP_SHOT_DIR"], !shotDir.isEmpty {
            let outURL = URL(fileURLWithPath: shotDir)
            host.view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: outURL.appendingPathComponent("wide-monokai-after-rail-collapse.png"))
        }
    }

    @MainActor
    func testEmptyPlaceholderAlignsWithFeedTextColumn() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = try Coordinator(directory: root.appendingPathComponent("data"))
        model.state.settings.terminalFontSize = 14
        let session = Session(projectID: "p", title: "Goal manager", workspace: root.path, manager: true)
        model.liveOutput.setFeed([], for: session.id)

        let workspace = WorkspaceWindow(primary: false)
        let view = AgentSessionFeedView(model: model, session: session, showsComposer: false)
            .environment(\.workspaceTheme, .monokai)
            .environment(\.workspaceWindow, workspace)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 220),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        window.contentView = host.view
        defer { window.contentView = nil }

        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(20))
            host.view.layoutSubtreeIfNeeded()
        }

        let rep = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsHigh) / host.view.bounds.height

        if let shotDir = ProcessInfo.processInfo.environment["YMUX_WORKGROUP_SHOT_DIR"], !shotDir.isEmpty {
            let outURL = URL(fileURLWithPath: shotDir)
            try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: outURL.appendingPathComponent("empty-placeholder-monokai.png"))
        }

        let bg = try XCTUnwrap(rep.colorAt(x: Int(4 * scale), y: Int(38 * scale))?.usingColorSpace(.sRGB))
        func hasInk(xRange: ClosedRange<Int>, yRange: ClosedRange<Int>) -> Bool {
            for y in yRange {
                let py = Int(CGFloat(y) * scale)
                for x in xRange {
                    let px = Int(CGFloat(x) * scale)
                    guard px >= 0, px < rep.pixelsWide, py >= 0, py < rep.pixelsHigh,
                          let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                    let delta = abs(c.redComponent - bg.redComponent)
                        + abs(c.greenComponent - bg.greenComponent)
                        + abs(c.blueComponent - bg.blueComponent)
                    if delta > 0.08 { return true }
                }
            }
            return false
        }

        // Empty-state text band sits near y = 26...52pt from top: left 0...28pt must stay clean margin,
        // while x = 32...180pt must contain the rendered placeholder text.
        XCTAssertFalse(
            hasInk(xRange: 0...28, yRange: 20...64),
            "Empty placeholder text must not sit flush against the left edge"
        )
        XCTAssertTrue(
            hasInk(xRange: 32...180, yRange: 20...64),
            "Empty placeholder text should start cleanly on the 34pt feed text column"
        )
    }
}
