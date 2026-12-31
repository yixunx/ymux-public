import AppKit
import SwiftUI
import XCTest
import YmuxCanvas
import YmuxCore
import YmuxProtocol
@testable import YmuxApp

final class AgentFeedUpgradeTests: XCTestCase {

    @MainActor func testNarrowTimestampColumnReservesEightDigitsBesideMetrics() throws {
        let date = try Date("2026-01-01T12:00:44Z", strategy: .iso8601)
        let block = FeedBlock.assistant(id: "x", text: "Reply", timestamp: date)
        let formatter = FeedStampFormatter(locale: Locale(identifier: "en_GB"), timeZone: TimeZone(secondsFromGMT: 0)!)
        let stamp = try XCTUnwrap(formatter.stamps(for: [FeedTurn(id: "t", blocks: [block], isActiveTurn: false)])["x"])
        XCTAssertEqual(stamp.short, "12:00:44")
        for size: CGFloat in [14, 18] {
            let column = FeedTimestampColumn(stamp: stamp, fontSize: size, theme: .githubLight)
            let width = NSHostingView(rootView: column).fittingSize.width
            let measured = NSHostingView(rootView: Text(verbatim: stamp.short).font(.system(size: size - 3).monospacedDigit())).fittingSize.width
            XCTAssertGreaterThanOrEqual(width, measured)
            for panel: CGFloat in [300, 420, 900] {
                let metrics = Text("+42 −7  exit 1").font(.system(size: size - 1.5).monospacedDigit()).fixedSize()
                let available = panel - 34 - 18 - 7
                XCTAssertLessThan(width + NSHostingView(rootView: metrics).fittingSize.width, available)
            }
        }
    }

    // MARK: - Prepend Anchor Preservation (Math + Real NSScrollView)

    func testPrependAdjustedOriginYMathFlippedAndUnflipped() {
        // Flipped: adding 600pt at top shifts originY down by +600pt to stay anchored.
        XCTAssertEqual(
            AgentFeedScrollState.prependAdjustedOriginY(
                baselineOriginY: 80,
                baselineDocHeight: 1000,
                newDocHeight: 1600,
                isFlipped: true
            ),
            680,
            accuracy: 0.01
        )
        // Unflipped: originY is measured from bottom, so prepending at top keeps originY identical.
        XCTAssertEqual(
            AgentFeedScrollState.prependAdjustedOriginY(
                baselineOriginY: 500,
                baselineDocHeight: 1000,
                newDocHeight: 1600,
                isFlipped: false
            ),
            500,
            accuracy: 0.01
        )
    }

    @MainActor
    func testScrollControllerPreservesViewportAnchorAcrossPrependAndSessionRestore() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 500))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 460, height: 1200))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)
        XCTAssertTrue(controller.isPinnedToBottom)

        // Scroll up near top to read history (unpins auto-follow).
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 60))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)

        // Prepare prepend and grow document height by +500pt (simulating prepending earlier turns).
        controller.prepareForPrepend()
        docView.frame.size.height = 1700
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 560, accuracy: 0.5)

        // Capture anchor for session A, switch to session B (pinned), then restore session A.
        let store = AgentFeedSessionStore()
        var activeKey: String? = nil
        store.switchActiveSession(from: &activeKey, to: "host:A", scrollController: controller)
        // Re-scroll A to 560 unpinned
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 560))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)

        // Switch to B -> B starts pinned to bottom
        store.switchActiveSession(from: &activeKey, to: "host:B", scrollController: controller)
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(store.scrollAnchor(for: "host:A")?.isPinnedToBottom, false)
        XCTAssertEqual(store.scrollAnchor(for: "host:A")?.scrollOriginY ?? 0, 560, accuracy: 0.5)

        // Switch back to A -> stays unpinned and restores originY without yanking to bottom
        store.switchActiveSession(from: &activeKey, to: "host:A", scrollController: controller)
        XCTAssertFalse(controller.isPinnedToBottom)
        docView.frame.size.height = 1700
        scrollView.layoutSubtreeIfNeeded()
        // Drain one main runloop tick for post-layout restore
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 560, accuracy: 1.0)

        // Expanding window on a bottom-pinned session resets back to compact default on revisit,
        // while an unpinned session keeps its expanded window.
        store.update("host:A") { $0.windowState.loadMoreOlder() }
        store.update("host:B") { $0.windowState.loadMoreOlder() }
        store.switchActiveSession(from: &activeKey, to: "host:B", scrollController: controller)
        XCTAssertEqual(store.state(for: "host:B").windowState, FeedWindowState())
        store.switchActiveSession(from: &activeKey, to: "host:A", scrollController: controller)
        XCTAssertNotEqual(store.state(for: "host:A").windowState, FeedWindowState())
    }

    @MainActor
    func testDelayedTimelineMountPreservesAnchorAcrossInterruptedSwitch() async throws {
        final class Flipped: NSView { override var isFlipped: Bool { true } }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 900))
        scroll.documentView = Flipped(frame: NSRect(x: 0, y: 0, width: 420, height: 2400))
        scroll.layoutSubtreeIfNeeded()
        let controller = AgentFeedScrollController()
        controller.attach(to: scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 385))
        let anchor = controller.captureAnchor()
        XCTAssertFalse(anchor.isPinnedToBottom)
        let outgoing = AgentFeedScrollAttachView.ScrollAttachNSView()
        outgoing.controller = controller
        outgoing.generation = controller.timelineGeneration
        scroll.documentView?.addSubview(outgoing)
        controller.detachTimeline()
        XCTAssertEqual(controller.captureAnchor(), anchor)
        controller.restoreAnchor(nil)
        controller.restoreAnchor(anchor)
        outgoing.attachIfPossible()
        scroll.contentView.scroll(to: .zero)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(controller.captureAnchor(), anchor)
        controller.restoreAnchor(nil)
        scroll.contentView.scroll(to: .zero)
        controller.restoreAnchor(anchor)
        controller.attach(to: scroll)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 385, accuracy: 0.5)
        XCTAssertFalse(controller.isPinnedToBottom)
    }

    // MARK: - Per-Session Store Isolation & New Reply Indicator

    @MainActor
    func testSessionStoreIsolatesDraftsErrorsExpansionsAndTracksUnseenReply() {
        let store = AgentFeedSessionStore()

        store.update("local:A") { s in
            s.draft = "Draft for A"
            s.composerError = "Error A"
            s.expandedIDs.insert("group:1")
            s.showFind = true
            s.findQuery = "needle"
            s.stepsExpanded = true
        }
        store.update("local:B") { s in
            s.draft = "Draft for B"
        }

        XCTAssertEqual(store.state(for: "local:A").draft, "Draft for A")
        XCTAssertEqual(store.state(for: "local:A").composerError, "Error A")
        XCTAssertTrue(store.isExpanded("group:1", for: "local:A"))
        XCTAssertEqual(store.state(for: "local:B").draft, "Draft for B")
        XCTAssertNil(store.state(for: "local:B").composerError)
        XCTAssertFalse(store.isExpanded("group:1", for: "local:B"))
        XCTAssertFalse(store.state(for: "local:B").showFind)
        XCTAssertFalse(store.state(for: "local:B").stepsExpanded)

        // New reply pill tracking while unpinned
        let initialItems = [AgentFeedItem(id: "a1", kind: .assistant, text: "First reply")]
        store.observeAssistantReply(items: initialItems, isPinnedToBottom: true, for: "local:A")
        XCTAssertFalse(store.state(for: "local:A").hasUnseenReply)

        // Assistant streams new reply while user is scrolled up -> flags unseen reply
        let updatedItems = initialItems + [AgentFeedItem(id: "a2", kind: .assistant, text: "New reply text")]
        store.observeAssistantReply(items: updatedItems, isPinnedToBottom: false, for: "local:A")
        XCTAssertTrue(store.state(for: "local:A").hasUnseenReply)

        // Returning to bottom clears unseen reply
        store.observeAssistantReply(items: updatedItems, isPinnedToBottom: true, for: "local:A")
        XCTAssertFalse(store.state(for: "local:A").hasUnseenReply)
    }

    // MARK: - TextKit 1 Markdown Measurement & Styling

    @MainActor
    func testPooledProseKeepsFirstAndLastLinesVisibleWhenShrinking() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        model.state.settings.terminalFontSize = 16
        func session(_ name: String, _ count: Int) -> Session {
            let session = Session(projectID: "p", title: name, workspace: root.path, manager: false)
            let lines = (1...count).map { "\(name) line \($0)" }.joined(separator: "\n")
            // Keep the entire first paragraph as a folded prompt preview.
            let text = lines + "\n\n" + String(repeating: "folded ", count: 250)
            model.liveOutput.setFeed([.init(id: name, kind: .user, text: text)], for: session.id)
            return session
        }
        let tall = session("Tall", 11), target = session("Target", 9), short = session("Short", 1)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1164, height: 740),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingController(rootView: AgentSessionFeedView(model: model, session: short))
        host.sizingOptions = []
        window.contentView = host.view
        typealias Prose = FeedProseTextView.SizedProseTextView
        func find(_ view: NSView) -> Prose? {
            if let prose = view as? Prose { return prose }
            return view.subviews.lazy.compactMap(find).first
        }
        func show(_ session: Session) throws -> Prose {
            host.rootView = AgentSessionFeedView(model: model, session: session)
            let end = Date().addingTimeInterval(3)
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                host.view.layoutSubtreeIfNeeded()
                if let view = find(host.view), view.string.hasPrefix(session.title), view.bounds.height > 0 { break }
            } while Date() < end
            let view = try XCTUnwrap(find(host.view))
            XCTAssertTrue(view.string.hasPrefix(session.title))
            return view
        }
        _ = try show(short)
        let baseline = try show(target)
        let frame = baseline.convert(baseline.bounds, to: host.view)
        let taller = try show(tall)
        XCTAssertGreaterThan(taller.frame.height, frame.height)
        // Observe the real pool handoff, before a subsequent layout or redraw can repair it.
        let center = NotificationCenter.default
        var handoffHeight: CGFloat?
        let token = center.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                       object: taller.textStorage, queue: .main) { [prefix = target.title] _ in
            MainActor.assumeIsolated {
                if taller.string.hasPrefix(prefix) { handoffHeight = taller.bounds.height }
            }
        }
        defer { center.removeObserver(token) }
        let view = try show(target)
        XCTAssertTrue(view === taller)
        XCTAssertLessThanOrEqual(try XCTUnwrap(handoffHeight), frame.height)
        XCTAssertEqual(view.convert(view.bounds, to: host.view), frame)
        XCTAssertEqual(view.bounds.origin, .zero)
        XCTAssertEqual(view.textContainerOrigin, .zero)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        func glyph(_ index: Int) -> NSRect {
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            return view.convert(rect, to: host.view)
        }
        XCTAssertEqual(glyph(0).minY, frame.minY)
        let last = glyph(layout.numberOfGlyphs - 1)
        XCTAssertTrue(frame.contains(last))
        XCTAssertEqual(last.maxY, frame.maxY)
    }

    @MainActor
    func testShortFeedKeepsCommittedLayoutThroughProbesAndSessionReuse() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Coordinator(directory: root)
        model.state.settings.terminalFontSize = 16
        let lead = Session(projectID: "p", title: "Lead", workspace: root.path, manager: false)
        let worker = Session(projectID: "p", title: "Worker", workspace: root.path, manager: false)
        let reply = "Posted. #101 answered in the discussion (awaiting owner confirmation); #102 dispatched to worker `5EEDF00D` in `demo_worker-branch-102`."
        let tools = (0..<42).map { AgentFeedItem(id: "t\($0)", kind: .tool, text: "read_file", toolStatus: .completed) }
        func update(_ text: String, in session: Session) {
            model.liveOutput.setFeed(tools + [.init(id: "reply", kind: .assistant, text: text)], for: session.id)
        }
        update(reply, in: lead)
        update("Worker\n\n" + reply, in: worker)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1164, height: 740),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingController(rootView: AgentSessionFeedView(model: model, session: lead))
        host.sizingOptions = []
        window.contentView = host.view
        typealias Prose = FeedProseTextView.SizedProseTextView
        func find(_ view: NSView) -> Prose? {
            if let prose = view as? Prose { return prose }
            return view.subviews.lazy.compactMap(find).first
        }
        @discardableResult
        func check(_ prefix: String, multiline: Bool) throws -> Prose {
            let end = Date().addingTimeInterval(3)
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                host.view.layoutSubtreeIfNeeded()
                if let view = find(host.view), view.string.hasPrefix(prefix), view.bounds.height > 0 { break }
            } while Date() < end
            let view = try XCTUnwrap(find(host.view))
            XCTAssertTrue(view.string.hasPrefix(prefix))
            let scroll = try XCTUnwrap(view.enclosingScrollView)
            XCTAssertLessThanOrEqual(try XCTUnwrap(scroll.documentView).frame.height, scroll.contentView.bounds.height)
            let layout = try XCTUnwrap(view.layoutManager)
            let container = try XCTUnwrap(view.textContainer)
            // SwiftUI may ask for another width without committing that size.
            // Check before a full redraw has a chance to repair the container.
            _ = host.sizeThatFits(in: CGSize(width: 300, height: 740))
            XCTAssertEqual(container.size.width, floor(view.bounds.width))
            XCTAssertEqual(view.bounds.origin, .zero)
            XCTAssertEqual(view.textContainerOrigin, .zero)
            XCTAssertTrue(view.visibleRect.contains(view.bounds))
            XCTAssertEqual(view.bounds.height > 25, multiline)
            XCTAssertEqual(view.intrinsicContentSize.height, view.bounds.height)
            layout.ensureLayout(for: container)
            XCTAssertEqual(ceil(layout.usedRect(for: container).maxY), view.bounds.height)
            let last = NSRange(location: layout.numberOfGlyphs - 1, length: 1)
            XCTAssertTrue(view.bounds.contains(layout.boundingRect(forGlyphRange: last, in: container)))
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let scale = CGFloat(image.pixelsHigh) / view.bounds.height
            // "Posted.", "Worker" and "Done." all begin with ordinary body text.
            // A clipped strip of code background must not count as painted text.
            let ink = (0..<Int(25 * scale)).filter { y in
                (0..<Int(40 * scale)).contains { x in
                    guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return pixel.alphaComponent > 0.5 && pixel.greenComponent > 0.6
                }
            }
            XCTAssertGreaterThan(CGFloat(ink.count) / scale, 9)
            return view
        }
        let first = try check("Posted.", multiline: true)
        XCTAssertLessThanOrEqual(first.bounds.width, 800)
        host.rootView = AgentSessionFeedView(model: model, session: worker)
        try check("Worker", multiline: true)
        host.rootView = AgentSessionFeedView(model: model, session: lead)
        XCTAssertTrue(try check("Posted.", multiline: true) === first)
        window.setContentSize(.init(width: 415, height: 740))
        try check("Posted.", multiline: true)
        update("Done. `ok`", in: lead)
        try check("Done.", multiline: false)
    }

    @MainActor
    func testInlineCodeSearchAndSelectionPaintAroundTheSameBaseline() throws {
        let markdown = "中文 `Coordinator.inspectSession` 和 `InspectionDrawer`。\n\n| Name | 状态 |\n|---|---|\n| `swift test` | 完成 |"
        var theme = WorkspaceTheme.graphite
        theme.surface = "00ff00"
        guard case .prose(let text) = FeedMarkdownCache.shared.renderFixture(
            for: markdown, fontSize: 16, theme: theme, highlightQuery: "Session"
        ).segments.first else { return XCTFail("Expected prose") }
        XCTAssertTrue(text.string.hasPrefix("中文 Coordinator.inspectSession 和 InspectionDrawer。"))
        let view = FeedProseTextView.SizedProseTextView(usingTextLayoutManager: false)
        let container = try XCTUnwrap(view.textContainer)
        let layout = FeedProseLayoutManager()
        container.replaceLayoutManager(layout)
        container.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(text)
        view.frame.size = view.measuredSize(forWidth: 300)
        view.selectedTextAttributes = [.backgroundColor: NSColor.red]
        let string = text.string as NSString
        let range = layout.glyphRange(for: container)

        // Paint just TextKit's backgrounds. Measure the visible bands in points
        // so the same checks work at 1x and 2x, without depending on antialiasing.
        func background() throws -> NSBitmapImageRep {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = context
            context.cgContext.translateBy(x: 0, y: view.bounds.height)
            context.cgContext.scaleBy(x: 1, y: -1)
            layout.drawBackground(forGlyphRange: range, at: .zero)
            return image
        }
        func check(_ image: NSBitmapImageRep, _ word: String, selected: Bool = false) throws {
            let glyph = layout.glyphIndexForCharacter(at: string.range(of: word).location)
            let box = layout.boundingRect(forGlyphRange: .init(location: glyph, length: 1), in: container)
            let line = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let scale = CGFloat(image.pixelsHigh) / view.bounds.height
            let x = Int(box.midX * scale)
            let rows = (Int(line.minY * scale)..<Int(line.maxY * scale)).filter { y in
                guard let pixel = image.colorAt(x: x, y: y) else { return false }
                guard pixel.alphaComponent > 0.25 else { return false }
                if selected { return pixel.redComponent > 0.9 }
                if word == "Session" { return pixel.redComponent > pixel.greenComponent }
                return pixel.greenComponent > 0.9
            }
            let top = CGFloat(try XCTUnwrap(rows.first, word)) / scale
            let bottom = CGFloat(try XCTUnwrap(rows.last, word) + 1) / scale
            XCTAssertEqual((top + bottom) / 2, line.midY, accuracy: 1, word)
            XCTAssertLessThan(bottom - top, line.height, word)
            XCTAssertGreaterThanOrEqual(bottom - top, 17, word)
            let baseline = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + layout.location(forGlyphAt: glyph).y
            let font = try XCTUnwrap(text.attribute(.font, at: string.range(of: word).location, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(baseline - font.capHeight / 2, line.midY, accuracy: 1.5, word)
        }
        let normal = try background()
        try check(normal, "Session")
        for word in ["Coordinator", "InspectionDrawer", "swift"] {
            XCTAssertNil(text.attribute(.backgroundColor, at: string.range(of: word).location, effectiveRange: nil))
        }
        view.setSelectedRange(string.range(of: "Coordinator"))
        try check(background(), "Coordinator", selected: true)
        let paragraph = string.range(of: "。")
        view.setSelectedRange(NSRange(location: 0, length: paragraph.location))
        let selected = try background()
        for word in ["中文", "Coordinator", "Session", "InspectionDrawer"] { try check(selected, word, selected: true) }
    }

    @MainActor
    func testTextKit1ProseMeasurementRespondsToWidthAndFontSize() {
        let md = """
        Here is a summary with **bold**, *italic*, `inline_code`, and a [link](https://example.com).

        - First bullet item that is long enough to wrap when the panel becomes narrower
        - Second bullet item
        """
        let segments14 = FeedMarkdownCache.shared.renderFixture(for: md, fontSize: 14, theme: .graphite, highlightQuery: "summary").segments
        XCTAssertEqual(segments14.count, 1)
        guard case .prose(let attr14) = segments14[0] else { return XCTFail("Expected prose") }

        let view = FeedProseTextView.SizedProseTextView(usingTextLayoutManager: false)
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(attr14)

        let wide = view.measuredSize(forWidth: 680)
        let narrow = view.measuredSize(forWidth: 260)
        XCTAssertGreaterThan(wide.height, 40)
        XCTAssertGreaterThan(narrow.height, wide.height)

        let segments20 = FeedMarkdownCache.shared.renderFixture(for: md, fontSize: 20, theme: .githubLight, highlightQuery: "").segments
        guard case .prose(let attr20) = segments20[0] else { return XCTFail("Expected prose") }
        view.cachedMeasurement = nil
        view.textStorage?.setAttributedString(attr20)
        let large = view.measuredSize(forWidth: 680)
        XCTAssertGreaterThan(large.height, wide.height)
    }

    /// Set YMUX_TABLE_SHOTS to a folder to look at it.
    @MainActor
    func testTablesFitThePanel() throws {
        let md = "All four runs did what was asked:\n\n| Command | Output | Exit |\n|---|---|---:|\n| `python3 greet.py Alice` | `Hello, Alice!` | 0 |\n| `python3 greet.py Alice --lang fr` | `Bonjour, Alice !` | 0 |\n| `python3 greet.py Alice --lang de` | stderr: `error: unsupported language 'de'. Supported languages: en, fr, ja.` | 2 |\n\nThe script defaults to `en`.\n\n| 命令 | 说明 | A | B | [Link](https://example.com) |\n|---|---|:-:|---:|---|\n| 运行 | 第一版用字典直接取值，未知语言会抛出 traceback | ✓ | 1,024 | |"
        for width in [260.0, 384, 680] {
            guard case .prose(let text) = FeedMarkdownCache.shared.renderFixture(for: md, fontSize: 14, theme: .graphite, highlightQuery: "").segments[0] else { return XCTFail("Expected prose") }
            XCTAssertFalse(text.string.contains("|"))
            let view = FeedProseTextView.SizedProseTextView(usingTextLayoutManager: false)
            view.textContainerInset = .zero; view.textContainer?.lineFragmentPadding = 0
            view.textStorage?.setAttributedString(text)
            let size = view.measuredSize(forWidth: width)
            let used = try XCTUnwrap(view.layoutManager).usedRect(for: try XCTUnwrap(view.textContainer))
            XCTAssertLessThanOrEqual(used.maxX, width + 1)
            guard let folder = ProcessInfo.processInfo.environment["YMUX_TABLE_SHOTS"] else { continue }
            view.frame = NSRect(origin: .zero, size: size); view.backgroundColor = NSColor(themeHex: WorkspaceTheme.graphite.background); view.drawsBackground = true
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("table-\(Int(width)).png"))
        }
    }

    // MARK: - Action Router Completeness Guard

    @MainActor
    func testActionRouterRejectsEvictedFullOutputInsteadOfReturningPreview() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("router-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try Coordinator(directory: root)
        var session = Session(projectID: "p1", title: "Agy", workspace: root.path, manager: false)
        session.modelChoice = ModelChoice(provider: .agy, model: "gemini-neon", effort: "high")
        let item = AgentFeedItem(
            id: "tool:clipped",
            kind: .tool,
            text: "run_command",
            title: "Big run",
            toolStatus: .completed,
            output: "only preview",
            outputTruncated: true,
            outputTotalChars: 30_000
        )

        let router = AgentFeedActionRouter()
        router.configure(model: coordinator, session: session)

        // No full output cached -> must report incomplete and return nil (never preview!).
        XCTAssertTrue(router.fullOutputCandidates(for: [item]).isEmpty)
        XCTAssertNil(router.verifiedCompleteFullOutput(for: item))
    }

    // MARK: - Right Panel Composer: Return Newline & Cmd+Return Send Isolation (#521)

    @MainActor
    func testFeedComposerReturnInsertsNewlineAndCmdReturnSubmitsOnlyRightPanel() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: window.contentView!.bounds)
        window.contentView = container

        // Simulate Goal Discussion's AttachmentTextView on the left and our FeedComposerTextView on the right.
        let leftGoalEditor = AttachmentTextView(usingTextLayoutManager: false)
        leftGoalEditor.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        leftGoalEditor.isEditable = true
        container.addSubview(leftGoalEditor)

        let rightComposer = FeedComposerTextView(usingTextLayoutManager: false)
        rightComposer.frame = NSRect(x: 450, y: 0, width: 400, height: 100)
        rightComposer.isEditable = true
        rightComposer.font = NSFont.systemFont(ofSize: 14)
        rightComposer.textContainerInset = NSSize(width: 0, height: 2)
        rightComposer.textContainer?.lineFragmentPadding = 0
        container.addSubview(rightComposer)

        var rightSubmitCount = 0
        var allowSend = true
        rightComposer.canSend = { allowSend }
        rightComposer.onSubmit = { rightSubmitCount += 1 }

        // Focus right composer.
        XCTAssertTrue(window.makeFirstResponder(rightComposer))
        rightComposer.string = "Line one"
        rightComposer.setSelectedRange(NSRange(location: 8, length: 0))

        // 1. Plain Return inserts a newline and does NOT submit!
        let plainReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        XCTAssertFalse(rightComposer.performKeyEquivalent(with: plainReturn))
        rightComposer.keyDown(with: plainReturn)
        XCTAssertEqual(rightSubmitCount, 0)
        XCTAssertEqual(rightComposer.string, "Line one\n")

        // 2. Cmd+Return (keyCode 36) submits right panel and consumes the event (returns true).
        let cmdReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        XCTAssertTrue(rightComposer.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(rightSubmitCount, 1)

        // 3. Keypad Cmd+Enter (keyCode 76) also submits right panel and consumes the event.
        let keypadCmdEnter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .numericPad],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{03}",
            charactersIgnoringModifiers: "\u{03}",
            isARepeat: false,
            keyCode: 76
        ))
        XCTAssertTrue(rightComposer.performKeyEquivalent(with: keypadCmdEnter))
        XCTAssertEqual(rightSubmitCount, 2)

        // 4. When canSend == false (empty draft), Cmd+Return does NOT submit, yet still returns true
        //    so the event cannot leak to Goal Discussion's Cmd+Return button.
        allowSend = false
        XCTAssertTrue(rightComposer.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(rightSubmitCount, 2)

        // 5. During active IME composition (marked text), Cmd+Return does NOT submit and yields to IME.
        allowSend = true
        rightComposer.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(rightComposer.hasMarkedText())
        XCTAssertFalse(rightComposer.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(rightSubmitCount, 2)
        rightComposer.unmarkText()

        // 6. When focus is in left Goal Discussion's AttachmentTextView, FeedComposerTextView
        //    MUST NOT intercept Cmd+Return!
        XCTAssertTrue(window.makeFirstResponder(leftGoalEditor))
        XCTAssertFalse(rightComposer.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(rightSubmitCount, 2)

        // 7. Multiline height grows smoothly from 1 line to 3 lines and caps at 6 lines.
        rightComposer.string = "One line"
        let h1 = rightComposer.measuredHeight(forWidth: 400, minLines: 1, maxLines: 6)
        rightComposer.string = "Line 1\nLine 2\nLine 3"
        let h3 = rightComposer.measuredHeight(forWidth: 400, minLines: 1, maxLines: 6)
        rightComposer.string = (1...12).map { "Line \($0)" }.joined(separator: "\n")
        let h12 = rightComposer.measuredHeight(forWidth: 400, minLines: 1, maxLines: 6)
        XCTAssertGreaterThan(h3, h1)
        XCTAssertGreaterThan(h12, h3)
        let h6 = rightComposer.measuredHeight(forWidth: 400, minLines: 6, maxLines: 6)
        XCTAssertEqual(h12, h6, accuracy: 0.5)
    }

    // MARK: - Wide Panel Full-Width Markdown Adaptation (#521)

    @MainActor
    func testWidePanelProseStopsAtFiftyEm() {
        let paragraph = String(repeating: "Full-width timeline prose adapts cleanly to wide inspector panels just like TUI panes. ", count: 6)
        let segments = FeedMarkdownCache.shared.renderFixture(for: paragraph, fontSize: 14, theme: .graphite, highlightQuery: "").segments
        guard case .prose(let attr) = segments.first else { return XCTFail("Expected prose") }

        let view = FeedProseTextView.SizedProseTextView(usingTextLayoutManager: false)
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(attr)

        let h420 = view.measuredSize(forWidth: 420)
        let h720 = view.measuredSize(forWidth: 720)
        let h960 = view.measuredSize(forWidth: 960)
        XCTAssertEqual(h960.width, 960, accuracy: 0.5)
        XCTAssertEqual(h960.height, h720.height)
        XCTAssertLessThan(h720.height, h420.height)
    }

    private func key(_ revision: Int, maxBlocks: Int = 9, query: String = "") -> AgentFeedBuilder.Key {
        .init(revision: revision, itemCount: 1, isActiveTurn: true, isRemote: false,
              canOpenRemoteInVSCode: false, filterQuery: query, visibleTurns: 3, maxBlocks: maxBlocks)
    }

    @MainActor
    func testSessionStoreCachesBuildByMaxBlocksAndEvictsOldestSessions() async throws {
        let store = AgentFeedSessionStore()
        let items = [AgentFeedItem(kind: .assistant, text: "**hello**")]
        func build(_ max: Int) async throws -> AgentFeedBuilder.Snapshot {
            try await store.builder(for: "s0").build(key: key(1, maxBlocks: max), items: items,
                                                     directories: [], fullOutputs: [:])
        }
        let first = try await build(9)
        let second = try await build(9)
        XCTAssertTrue(first === second)
        XCTAssertEqual(first.markdown["**hello**"], FeedMarkdown.parse("**hello**"))
        let expanded = try await build(25)
        XCTAssertFalse(first === expanded)
        for i in 1...33 { _ = store.builder(for: "s\(i)") }
        let evicted = try await build(25)
        XCTAssertFalse(expanded === evicted)
        let filtered = try await store.builder(for: "s0").build(
            key: key(1, maxBlocks: 25, query: "absent"), items: items, directories: [], fullOutputs: [:])
        XCTAssertTrue(filtered.result.turns.isEmpty)
    }

    @MainActor
    func testCancelledBuildCannotPublishAfterReturningToSameSession() async throws {
        let renderer = AgentFeedRenderer()
        let old = try await AgentFeedBuilder().build(key: key(1), items: [.init(kind: .assistant, text: "old")],
                                                      directories: [], fullOutputs: [:])
        let newest = try await AgentFeedBuilder().build(key: key(2), items: [.init(kind: .assistant, text: "new")],
                                                         directories: [], fullOutputs: [:])
        let (started, start) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        renderer.request(for: "A") {
            start.finish()
            for await _ in gate {}
            return old
        }
        for await _ in started {}
        renderer.request(for: "B") { old }
        renderer.request(for: "A") { newest }
        XCTAssertNil(renderer.snapshot(for: "A"))
        XCTAssertNil(renderer.snapshot(for: "B"))
        release.finish()
        try await awaitSnapshot(newest, in: renderer, for: "A")
        XCTAssertNil(renderer.snapshot(for: "B"))
        renderer.cancel()
        XCTAssertNil(renderer.snapshot(for: "A"))
    }

    @MainActor
    func testStreamingCoalescesToNewestSnapshotWithoutClearingRenderedRows() async throws {
        let renderer = AgentFeedRenderer()
        let builder = AgentFeedBuilder()
        func build(_ n: Int) async throws -> AgentFeedBuilder.Snapshot {
            let item = AgentFeedItem(id: "reply", kind: .assistant, text: String(repeating: "x", count: n))
            return try await builder.build(key: key(n), items: [item], directories: [], fullOutputs: [:])
        }
        let first = try await build(1)
        let second = try await build(2)
        let latest = try await build(4)
        renderer.request(for: "A") { first }
        try await awaitSnapshot(first, in: renderer, for: "A")

        let (started, start) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        renderer.request(for: "A") {
            start.finish()
            for await _ in gate {}
            return second
        }
        for await _ in started {}
        renderer.request(for: "A") { XCTFail("Superseded pending build ran"); return second }
        renderer.request(for: "A") { latest }
        XCTAssertTrue(renderer.snapshot(for: "A") === first)
        release.finish()
        try await awaitSnapshot(latest, in: renderer, for: "A")
        XCTAssertNotNil(renderer.snapshot(for: "A")?.markdown["xxxx"])
        renderer.request(for: "B") { first }
        XCTAssertNil(renderer.snapshot(for: "A"))
        XCTAssertNil(renderer.snapshot(for: "B"))
        renderer.cancel()
    }

    @MainActor
    private func awaitSnapshot(_ expected: AgentFeedBuilder.Snapshot, in renderer: AgentFeedRenderer,
                               for key: String) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while renderer.snapshot(for: key) !== expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(renderer.snapshot(for: key) === expected)
    }
}

extension FeedMarkdownCache {
    func renderFixture(for text: String, fontSize: CGFloat, theme: WorkspaceTheme, highlightQuery: String) -> (identity: Int, segments: [RenderedSegment]) {
        render(for: text, parsed: FeedMarkdown.parse(text), fontSize: fontSize, theme: theme, highlightQuery: highlightQuery)
    }
}
