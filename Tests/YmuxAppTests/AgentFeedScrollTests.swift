import AppKit
import XCTest
@testable import YmuxApp

final class AgentFeedScrollTests: XCTestCase {

    // MARK: - FeedScrollMetrics

    func testMetricsFlippedAndUnflippedGeometry() {
        let flipped = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 1200,
            viewportHeight: 600,
            scrollOriginY: 580,
            isFlipped: true
        )
        XCTAssertEqual(flipped.scrollableHeight, 600, accuracy: 0.01)
        XCTAssertEqual(flipped.topOriginY, 0, accuracy: 0.01)
        XCTAssertEqual(flipped.bottomOriginY, 600, accuracy: 0.01)
        XCTAssertEqual(flipped.distanceFromBottom, 20, accuracy: 0.01)

        let unflipped = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 1200,
            viewportHeight: 600,
            scrollOriginY: 20,
            isFlipped: false
        )
        XCTAssertEqual(unflipped.scrollableHeight, 600, accuracy: 0.01)
        XCTAssertEqual(unflipped.topOriginY, 600, accuracy: 0.01)
        XCTAssertEqual(unflipped.bottomOriginY, 0, accuracy: 0.01)
        XCTAssertEqual(unflipped.distanceFromBottom, 20, accuracy: 0.01)

        let short = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 200,
            viewportHeight: 600,
            scrollOriginY: 0,
            isFlipped: true
        )
        XCTAssertEqual(short.scrollableHeight, 0, accuracy: 0.01)
        XCTAssertEqual(short.bottomOriginY, 0, accuracy: 0.01)
        XCTAssertEqual(short.distanceFromBottom, 0, accuracy: 0.01)
    }

    func testMetricsRespectContentInsets() {
        let metrics = FeedScrollMetrics(
            documentMinY: 0,
            documentHeight: 1000,
            viewportHeight: 500,
            scrollOriginY: 500,
            topInset: 10,
            bottomInset: 20,
            isFlipped: true
        )
        XCTAssertEqual(metrics.topOriginY, -10, accuracy: 0.01)
        XCTAssertEqual(metrics.bottomOriginY, 520, accuracy: 0.01)
        XCTAssertEqual(metrics.scrollableHeight, 530, accuracy: 0.01)
        XCTAssertEqual(metrics.distanceFromBottom, 20, accuracy: 0.01)
    }

    // MARK: - AgentFeedScrollState (Phenomena A, B, C & auto-follow transitions)

    func testPinnedStateTracksContentGrowthAndShrinkThroughTurnLifecycle() {
        var state = AgentFeedScrollState()

        // Initial idle state settled at bottom (docH=1000, clipH=600 -> maxY=400).
        let initial = FeedScrollMetrics(documentHeight: 1000, viewportHeight: 600, scrollOriginY: 0)
        XCTAssertEqual(state.handleLayoutChange(metrics: initial), .pinToBottom(400))
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1000, viewportHeight: 600, scrollOriginY: 400)
        XCTAssertTrue(state.isPinnedToBottom)

        // Phenomenon A: user message arrives (+96pt), then Thinking… appears (+27pt) separately.
        let afterUser = FeedScrollMetrics(documentHeight: 1096, viewportHeight: 600, scrollOriginY: 400)
        XCTAssertEqual(state.handleLayoutChange(metrics: afterUser), .pinToBottom(496))
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1096, viewportHeight: 600, scrollOriginY: 496)
        XCTAssertTrue(state.isPinnedToBottom)

        let afterThinking = FeedScrollMetrics(documentHeight: 1123, viewportHeight: 600, scrollOriginY: 496)
        XCTAssertEqual(state.handleLayoutChange(metrics: afterThinking), .pinToBottom(523))
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1123, viewportHeight: 600, scrollOriginY: 523)
        XCTAssertTrue(state.isPinnedToBottom)

        // Tool expands (+300pt) then collapses (-240pt).
        let afterToolExpand = FeedScrollMetrics(documentHeight: 1423, viewportHeight: 600, scrollOriginY: 523)
        XCTAssertEqual(state.handleLayoutChange(metrics: afterToolExpand), .pinToBottom(823))
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1423, viewportHeight: 600, scrollOriginY: 823)

        let afterToolCollapse = FeedScrollMetrics(documentHeight: 1183, viewportHeight: 600, scrollOriginY: 823)
        XCTAssertEqual(state.handleLayoutChange(metrics: afterToolCollapse), .pinToBottom(583))
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1183, viewportHeight: 600, scrollOriginY: 583)

        // Phenomenon B: "Posted." arrives (+30pt), then next frame Thinking… disappears (-27pt).
        let afterPosted = FeedScrollMetrics(documentHeight: 1213, viewportHeight: 600, scrollOriginY: 583)
        XCTAssertEqual(state.handleLayoutChange(metrics: afterPosted), .pinToBottom(613))
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1213, viewportHeight: 600, scrollOriginY: 613)

        let afterTurnEnd = FeedScrollMetrics(documentHeight: 1186, viewportHeight: 600, scrollOriginY: 613)
        XCTAssertEqual(state.handleLayoutChange(metrics: afterTurnEnd), .pinToBottom(586))
        XCTAssertTrue(state.isPinnedToBottom)
    }

    func testBoundsChangeFromContentOrViewportResizeDoesNotDetach() {
        var state = AgentFeedScrollState()
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1000, viewportHeight: 600, scrollOriginY: 400)

        // Content grew before frame notification arrived, leaving scrollOriginY at 400 (dist=120 > threshold).
        let grew = FeedScrollMetrics(documentHeight: 1120, viewportHeight: 600, scrollOriginY: 400)
        XCTAssertEqual(state.handleBoundsChange(metrics: grew), .pinToBottom(520))
        XCTAssertTrue(state.isPinnedToBottom)
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1120, viewportHeight: 600, scrollOriginY: 520)

        // Steps bar expanded, shrinking viewportHeight from 600 to 500.
        let viewportShrank = FeedScrollMetrics(documentHeight: 1120, viewportHeight: 500, scrollOriginY: 520)
        XCTAssertEqual(state.handleBoundsChange(metrics: viewportShrank), .pinToBottom(620))
        XCTAssertTrue(state.isPinnedToBottom)
    }

    func testLiveScrollUpDetachesAndNeverFightsStreamingUntilBackAtBottom() {
        var state = AgentFeedScrollState()
        let atBottom = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 600)
        state.lastMetrics = atBottom

        state.beginLiveScroll(metrics: atBottom)
        // Small jitter within threshold stays pinned.
        let smallUp = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 592)
        XCTAssertEqual(state.handleBoundsChange(metrics: smallUp), .none)
        XCTAssertTrue(state.isPinnedToBottom)

        // Scrolling past detach threshold unpins auto-follow.
        let scrolledUp = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 450)
        XCTAssertEqual(state.handleBoundsChange(metrics: scrolledUp), .none)
        XCTAssertFalse(state.isPinnedToBottom)

        // Incoming stream chunk during live scroll does NOT fight the user.
        let grewMidGesture = FeedScrollMetrics(documentHeight: 1260, viewportHeight: 600, scrollOriginY: 450)
        XCTAssertEqual(state.handleLayoutChange(metrics: grewMidGesture), .none)
        XCTAssertFalse(state.isPinnedToBottom)

        XCTAssertEqual(state.endLiveScroll(metrics: grewMidGesture), .none)
        XCTAssertFalse(state.isPinnedToBottom)

        // Streaming chunk after gesture ended stays unpinned and does not yank back.
        let grewLater = FeedScrollMetrics(documentHeight: 1320, viewportHeight: 600, scrollOriginY: 450)
        XCTAssertEqual(state.handleLayoutChange(metrics: grewLater), .none)
        XCTAssertFalse(state.isPinnedToBottom)

        // User scrolls back down near bottom -> re-pins and snaps cleanly on endLiveScroll.
        state.beginLiveScroll(metrics: grewLater)
        let nearBottom = FeedScrollMetrics(documentHeight: 1320, viewportHeight: 600, scrollOriginY: 714)
        XCTAssertEqual(state.handleBoundsChange(metrics: nearBottom), .none)
        XCTAssertTrue(state.isPinnedToBottom)
        XCTAssertEqual(state.endLiveScroll(metrics: nearBottom), .pinToBottom(720))
        XCTAssertTrue(state.isPinnedToBottom)
    }

    func testDiscreteMouseWheelScrollUpDetachesAndScrollDownReattaches() {
        var state = AgentFeedScrollState()
        state.lastMetrics = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 600)

        // Discrete scroll up (no beginLiveScroll).
        let wheelUp = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 420)
        XCTAssertEqual(state.handleBoundsChange(metrics: wheelUp), .none)
        XCTAssertFalse(state.isPinnedToBottom)

        // Discrete scroll back down within reattachThreshold re-pins.
        let wheelDown = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 595)
        XCTAssertEqual(state.handleBoundsChange(metrics: wheelDown), .none)
        XCTAssertTrue(state.isPinnedToBottom)
    }

    func testExplicitPinAndSessionResetRestoreAutoFollow() {
        var state = AgentFeedScrollState()
        state.isPinnedToBottom = false
        let scrolledUp = FeedScrollMetrics(documentHeight: 1200, viewportHeight: 600, scrollOriginY: 200)
        state.lastMetrics = scrolledUp

        XCTAssertEqual(state.requestPinToBottom(current: scrolledUp), .pinToBottom(600))
        XCTAssertTrue(state.isPinnedToBottom)

        state.isPinnedToBottom = false
        state.resetForSession()
        XCTAssertTrue(state.isPinnedToBottom)
        XCTAssertNil(state.lastMetrics)
    }

    // MARK: - Live AppKit NSScrollView integration

    @MainActor
    func testControllerPinsAndDetachesAgainstRealNSScrollView() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 500))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 420, height: 1000))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)

        // Initial attach pins to exact true bottom (1000 - 500 = 500).
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 500, accuracy: 0.5)

        // Phenomenon A: document grows (user message + Thinking…).
        docView.frame.size.height = 1120
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 620, accuracy: 0.5)

        // Phenomenon B: document shrinks when Thinking… disappears on turn end.
        docView.frame.size.height = 1093
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 593, accuracy: 0.5)

        // Viewport shrinks (steps bar expands or window resizes).
        scrollView.frame.size.height = 420
        scrollView.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 673, accuracy: 0.5)

        // User scrolls up to read history -> pauses auto-follow.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 250))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 250, accuracy: 0.5)

        // New messages arrive while scrolled up -> stays at 250, never yanks back.
        docView.frame.size.height = 1220
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 250, accuracy: 0.5)

        // User clicks Latest / sends message -> re-pins to exact bottom (1220 - 420 = 800).
        controller.scrollToBottom(animated: false)
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 800, accuracy: 0.5)

        // User scrolls up then manually scrolls back down -> consistent bottom & re-pinned.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 300))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 800))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 800, accuracy: 0.5)
    }

    @MainActor
    func testControllerHandlesShortDocumentGrowingPastViewportAndShrinkingBack() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 500))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)

        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)

        // Grows past viewport -> pins cleanly to bottom (900 - 500 = 400).
        docView.frame.size.height = 900
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 400, accuracy: 0.5)

        // User scrolls up -> unpins.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 100))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)

        // Document shrinks back below viewport height -> re-pins and hides Latest button.
        docView.frame.size.height = 300
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)
    }

    @MainActor
    func testControllerRealignsWhenContentChangesDuringAnimatedLatestScroll() async {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 500))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 420, height: 1100))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 150))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)

        // Click Latest (animated) and immediately shrink document (simulating turn end mid-animation).
        controller.scrollToBottom(animated: true)
        XCTAssertTrue(controller.isPinnedToBottom)
        docView.frame.size.height = 1040

        try? await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 540, accuracy: 0.5)
    }
}
