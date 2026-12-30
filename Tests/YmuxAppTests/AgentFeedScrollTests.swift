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

    // MARK: - Tall Viewport Upward Scroll & Pinned/Unpinned Prepend

    func testResolvePrependMathCoversPinnedShortViewportPinnedNearBottomAndUnpinned() {
        // 1. Pinned short viewport (doc 600 < viewport 900) grows past viewport (doc 1600 -> bottomOriginY 700).
        // Must unpin and step slightly above bottom so newly loaded earlier content is visible and streaming won't re-pin.
        let shortBaseline = AgentFeedScrollState.PrependBaseline(
            originY: 0,
            docHeight: 600,
            viewportHeight: 900,
            scrollableHeight: 0,
            isFlipped: true,
            wasPinnedToBottom: true
        )
        let grownMetrics = FeedScrollMetrics(documentHeight: 1600, viewportHeight: 900, scrollOriginY: 0, isFlipped: true)
        let resGrown = AgentFeedScrollState.resolvePrepend(baseline: shortBaseline, newMetrics: grownMetrics)
        XCTAssertFalse(resGrown.isPinnedToBottom)
        XCTAssertFalse(resGrown.stillFitsViewport)
        XCTAssertEqual(resGrown.targetOriginY, 640, accuracy: 0.5)

        // 2. Pinned short viewport grows (600 -> 800) but still fits inside viewport (900).
        let stillShortMetrics = FeedScrollMetrics(documentHeight: 800, viewportHeight: 900, scrollOriginY: 0, isFlipped: true)
        let resShort = AgentFeedScrollState.resolvePrepend(baseline: shortBaseline, newMetrics: stillShortMetrics)
        XCTAssertTrue(resShort.isPinnedToBottom)
        XCTAssertTrue(resShort.stillFitsViewport)
        XCTAssertEqual(resShort.targetOriginY, 0, accuracy: 0.5)

        // 3. Unpinned reader near top (originY 80, doc 1200 -> 1800) preserves exact anchor (680) without jumping.
        let unpinnedBaseline = AgentFeedScrollState.PrependBaseline(
            originY: 80,
            docHeight: 1200,
            viewportHeight: 900,
            scrollableHeight: 300,
            isFlipped: true,
            wasPinnedToBottom: false
        )
        let unpinnedNew = FeedScrollMetrics(documentHeight: 1800, viewportHeight: 900, scrollOriginY: 80, isFlipped: true)
        let resUnpinned = AgentFeedScrollState.resolvePrepend(baseline: unpinnedBaseline, newMetrics: unpinnedNew)
        XCTAssertFalse(resUnpinned.isPinnedToBottom)
        XCTAssertEqual(resUnpinned.targetOriginY, 680, accuracy: 0.5)

        // 4. Unflipped coordinate system while pinned to bottom (bottomOriginY 0, topOriginY 700).
        let unflippedBaseline = AgentFeedScrollState.PrependBaseline(
            originY: 0,
            docHeight: 600,
            viewportHeight: 900,
            scrollableHeight: 0,
            isFlipped: false,
            wasPinnedToBottom: true
        )
        let unflippedGrown = FeedScrollMetrics(documentHeight: 1600, viewportHeight: 900, scrollOriginY: 0, isFlipped: false)
        let resUnflipped = AgentFeedScrollState.resolvePrepend(baseline: unflippedBaseline, newMetrics: unflippedGrown)
        XCTAssertFalse(resUnflipped.isPinnedToBottom)
        XCTAssertEqual(resUnflipped.targetOriginY, 60, accuracy: 0.5)
    }

    @MainActor
    func testUpwardScrollInTallViewportLoadsOlderUnpinsAndResistsStreamingUntilReattached() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        // Tall viewport (900pt) with short initial 9-block content (600pt -> scrollableHeight == 0).
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 900))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 460, height: 600))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)
        controller.hasMoreOlderContent = true

        var loadCalls = 0
        controller.onNearTop = {
            loadCalls += 1
        }

        XCTAssertTrue(controller.isPinnedToBottom)

        // Momentum, downward, horizontal, and tiny sub-threshold trackpad jitters must NOT trigger load.
        controller.handleScrollWheelEvent(deltaY: 20, hasPreciseDeltas: true, momentumPhase: .changed)
        controller.handleScrollWheelEvent(deltaY: -20, hasPreciseDeltas: true)
        controller.handleScrollWheelEvent(deltaY: 4, deltaX: 12, hasPreciseDeltas: true)
        controller.handleScrollWheelEvent(deltaY: 3, hasPreciseDeltas: true, phase: .began)
        XCTAssertEqual(loadCalls, 0)

        // Upward trackpad scroll crossing threshold triggers batch 1; content grows 600 -> 800 (still fits viewport).
        controller.handleScrollWheelEvent(deltaY: 5, hasPreciseDeltas: true, phase: .changed)
        XCTAssertEqual(loadCalls, 1)
        docView.frame.size.height = 800
        // Still fits viewport -> stays pinned (no spurious Latest pill) and origin remains 0.
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)

        // Second upward scroll (discrete mouse wheel) triggers batch 2; content grows 800 -> 1600 (> viewport 900).
        controller.handleScrollWheelEvent(deltaY: 1, hasPreciseDeltas: false)
        XCTAssertEqual(loadCalls, 2)
        docView.frame.size.height = 1600

        // Must unpin cleanly and reveal earlier content above original viewport without yanking to bottom (700).
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 640, accuracy: 0.5)

        // Drain main runloop to confirm any previously queued schedulePostLayoutPin does NOT yank back to bottom.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 640, accuracy: 0.5)

        // Incoming streaming text grows doc 1600 -> 1680 -> must remain unpinned at 640.
        docView.frame.size.height = 1680
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 640, accuracy: 0.5)

        // Continuing to scroll near top (originY = 80) triggers batch 3 and preserves exact anchor (+500 -> 580).
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 80))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertEqual(loadCalls, 3)
        docView.frame.size.height = 2180
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 580, accuracy: 0.5)

        // Clicking Latest re-pins to exact bottom (2180 - 900 = 1280) and resumes auto-follow.
        controller.scrollToBottom(animated: false)
        XCTAssertTrue(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1280, accuracy: 0.5)
        docView.frame.size.height = 2240
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1340, accuracy: 0.5)
    }

    @MainActor
    func testLoadEarlierButtonClickPreservesAnchorInBothPinnedAndUnpinnedStatesAndTwoPassLayout() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 900))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 460, height: 600))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)
        controller.hasMoreOlderContent = true

        // 1. Click "Load earlier" while pinned with 2-pass layout: pass 1 (600 -> 880, <= 900), pass 2 (880 -> 1500, > 900).
        controller.prepareForPrepend()
        docView.frame.size.height = 880
        XCTAssertTrue(controller.isPinnedToBottom)
        docView.frame.size.height = 1500
        XCTAssertFalse(controller.isPinnedToBottom)
        // Bottom would be 600; stepped up by 60pt reveal to 540 so newly loaded messages show immediately.
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 540, accuracy: 0.5)

        // 2. Scroll to originY = 150 (unpinned) and click "Load earlier" again -> exact anchor preserved (+400 -> 550).
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 150))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(controller.isPinnedToBottom)
        controller.prepareForPrepend()
        docView.frame.size.height = 1900
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 550, accuracy: 0.5)
    }

    @MainActor
    func testScrollWheelHitTestingAndTinyScrollableRangeBelowDetachThreshold() throws {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 900),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 900))
        window.contentView = container

        // Right-pane feed scrollView sits at x: 450..900 with scrollableHeight == 8 (<= detachThreshold 14).
        let scrollView = NSScrollView(frame: NSRect(x: 450, y: 0, width: 450, height: 900))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 450, height: 908))
        scrollView.documentView = docView
        container.addSubview(scrollView)
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)
        controller.hasMoreOlderContent = true

        var loadCalls = 0
        controller.onNearTop = { loadCalls += 1 }

        // Scrollable range (8pt) cannot cross detachThreshold (14pt); upward scroll at top must still load older.
        XCTAssertTrue(AgentFeedScrollState.shouldLoadOlderOnUpwardScroll(
            metrics: FeedScrollMetrics(documentHeight: 908, viewportHeight: 900, scrollOriginY: 8)
        ))
        controller.handleScrollWheelEvent(deltaY: 16, hasPreciseDeltas: true)
        XCTAssertEqual(loadCalls, 1)

        // Verify real CGEvent -> NSEvent location check ignores events outside scrollView bounds.
        docView.frame.size.height = 1700
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let beforeOutside = loadCalls
        if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 24, wheel2: 0, wheel3: 0) {
            // Left half (x = 50) is outside right-pane scrollView (x = 450..900).
            cg.location = CGPoint(x: window.frame.minX + 50, y: 200)
            if let ev = NSEvent(cgEvent: cg) {
                controller.handleScrollWheel(ev)
            }
        }
        XCTAssertEqual(loadCalls, beforeOutside)
    }

    @MainActor
    func testStalePrependTimeoutAndEndLiveScrollDuringPrependDoNotRepin() async {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 900))
        scrollView.hasVerticalScroller = true
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 460, height: 600))
        scrollView.documentView = docView
        scrollView.layoutSubtreeIfNeeded()

        let controller = AgentFeedScrollController()
        controller.attach(to: scrollView)
        controller.hasMoreOlderContent = true

        // First prepend completes quickly (600 -> 780, still short).
        controller.prepareForPrepend()
        docView.frame.size.height = 780
        XCTAssertTrue(controller.isPinnedToBottom)

        // Wait 180ms, then start a second prepend while live-scrolling ends before layout finishes.
        try? await Task.sleep(for: .milliseconds(180))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        controller.prepareForPrepend()
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)

        // Wait past the first prepend's 300ms timeout (180 + 160 = 340ms > 300ms, but < 300ms since second prepend).
        try? await Task.sleep(for: .milliseconds(160))

        // Second prepend's layout now lands (780 -> 1500): stale timeout must NOT have cleared prependBaseline!
        docView.frame.size.height = 1500
        XCTAssertFalse(controller.isPinnedToBottom)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 540, accuracy: 0.5)
    }
}
