import AppKit
import SwiftUI

/// Snapshot of the feed `NSScrollView` geometry used for bottom-pinning and user-scroll detection.
struct FeedScrollMetrics: Equatable {
    var documentMinY: CGFloat = 0
    var documentHeight: CGFloat
    var viewportHeight: CGFloat
    var scrollOriginY: CGFloat
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var isFlipped: Bool = true

    var documentMaxY: CGFloat { documentMinY + documentHeight }

    /// Scroll origin Y at which the top edge of the document aligns with the top of the viewport.
    var topOriginY: CGFloat {
        if isFlipped {
            return documentMinY - topInset
        } else {
            let maxOrigin = documentMaxY + topInset - viewportHeight
            return max(documentMinY - bottomInset, maxOrigin)
        }
    }

    /// Scroll origin Y at which the bottom edge of the document aligns with the bottom of the viewport.
    var bottomOriginY: CGFloat {
        if isFlipped {
            let maxOrigin = documentMaxY + bottomInset - viewportHeight
            return max(documentMinY - topInset, maxOrigin)
        } else {
            return documentMinY - bottomInset
        }
    }

    /// Total scrollable vertical range in points. Zero when all content fits within the viewport.
    var scrollableHeight: CGFloat {
        let contentSpan = documentHeight + topInset + bottomInset
        return max(0, contentSpan - viewportHeight)
    }

    /// Positive points remaining between the current viewport bottom and the true document bottom.
    /// Negative when rubber-banding past the bottom.
    var distanceFromBottom: CGFloat {
        guard scrollableHeight > 0.5 else { return 0 }
        if isFlipped {
            return bottomOriginY - scrollOriginY
        } else {
            return scrollOriginY - bottomOriginY
        }
    }

    /// Positive delta when the user moved upward (away from bottom) relative to `previous`.
    func upwardDelta(from previous: FeedScrollMetrics) -> CGFloat {
        if isFlipped {
            return previous.scrollOriginY - scrollOriginY
        } else {
            return scrollOriginY - previous.scrollOriginY
        }
    }

    /// Positive delta when the user moved downward (toward bottom) relative to `previous`.
    func downwardDelta(from previous: FeedScrollMetrics) -> CGFloat {
        -upwardDelta(from: previous)
    }
}

/// Saved scroll position for restoring a session when switching back without `.id(s.id)`.
struct FeedScrollAnchor: Equatable {
    var isPinnedToBottom: Bool
    var scrollOriginY: CGFloat
    var distanceFromBottom: CGFloat
    var documentHeight: CGFloat
    var row: FeedReadingRow?
}

struct FeedReadingRow: Equatable {
    var id: String
    var top: CGFloat
}

struct FeedRowFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// A lazy group's height is an estimate until its rows have been measured.
/// Restore a reader by row and offset, not an absolute Y in the old estimate.
struct FeedTimelineScroll<Content: View>: View {
    let controller: AgentFeedScrollController
    let jump: FeedToolJump?
    let restore: FeedReadingRow?
    @ViewBuilder let content: () -> Content
    @State private var pending: FeedReadingRow?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(content: content)
                .onAppear {
                    guard jump == nil, let restore else { return }
                    pending = restore
                    proxy.scrollTo(restore.id, anchor: .top)
                    // A turn may have ended while away. Don't apply a stale
                    // offset if the reader opens that folded group later.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { pending = nil }
                }
                .onChange(of: jump, initial: true) { _, jump in
                    // Let a folded group open before asking the lazy stack to
                    // materialize the destination for ScrollMarker to center.
                    guard let jump, !jump.didScroll else { return }
                    pending = nil
                    let generation = controller.timelineGeneration
                    DispatchQueue.main.async {
                        guard controller.timelineGeneration == generation, !jump.didScroll else { return }
                        proxy.scrollTo(jump.id, anchor: .center)
                    }
                }
                .onPreferenceChange(FeedRowFrames.self) { frames in
                    controller.readingRow = frames.first { _, rect in
                        rect.minY <= 0 && rect.maxY > -1
                    }.map { FeedReadingRow(id: $0.key, top: $0.value.minY) }
                    if let row = pending, let frame = frames[row.id] {
                        pending = nil
                        // Wait for SwiftUI to commit scrollTo before applying
                        // the saved offset within this variable-height row.
                        let generation = controller.timelineGeneration
                        DispatchQueue.main.async {
                            guard controller.timelineGeneration == generation else { return }
                            controller.adjustReadingPosition(by: frame.minY - row.top)
                        }
                    }
                }
        }
    }
}

/// Pure, deterministic state machine governing bottom-pinning and auto-follow in `AgentSessionFeedView`.
///
/// Design invariants:
/// - Layout or content-height changes (streaming chunks, `Thinking…` appearing/disappearing, tool cards
///   expanding/collapsing, steps bar toggling, composer growth, window resize, font change) must NEVER
///   falsely detach `isPinnedToBottom`.
/// - When `isPinnedToBottom` is `true` and the user is not mid-gesture, any layout change keeps the
///   viewport flush with the true document bottom (`distanceFromBottom == 0`).
/// - Deliberate user upward scrolling beyond `detachThreshold` pauses auto-follow (`isPinnedToBottom = false`)
///   so history reading is never interrupted by incoming updates.
/// - Scrolling back within `reattachThreshold` of the bottom, collapsing content so it fits in the
///   viewport, clicking Latest, or sending a message resumes auto-follow.
struct AgentFeedScrollState: Equatable {
    static let defaultDetachThreshold: CGFloat = 14
    static let defaultReattachThreshold: CGFloat = 14
    private static let geometryEpsilon: CGFloat = 0.5

    var isPinnedToBottom: Bool = true
    var isLiveScrolling: Bool = false
    var isAnimatingToBottom: Bool = false
    var lastMetrics: FeedScrollMetrics?
    var detachThreshold: CGFloat = defaultDetachThreshold
    var reattachThreshold: CGFloat = defaultReattachThreshold

    enum Action: Equatable {
        case none
        case pinToBottom(CGFloat)
    }

    struct PrependBaseline: Equatable {
        var originY: CGFloat
        var docHeight: CGFloat
        var viewportHeight: CGFloat
        var scrollableHeight: CGFloat
        var isFlipped: Bool
        var wasPinnedToBottom: Bool
        /// Minimum upward offset away from `bottomOriginY` when prepending from a bottom-pinned state
        /// so newly loaded earlier messages become visible and auto-follow detaches cleanly.
        var minUnpinReveal: CGFloat = 60
    }

    struct PrependResolution: Equatable {
        var targetOriginY: CGFloat
        var isPinnedToBottom: Bool
        var stillFitsViewport: Bool
    }

    /// Computes the adjusted `scrollOriginY` after prepending content at the top of the document
    /// so the user's visible viewport stays anchored to the same content without jumping.
    static func prependAdjustedOriginY(
        baselineOriginY: CGFloat,
        baselineDocHeight: CGFloat,
        newDocHeight: CGFloat,
        isFlipped: Bool
    ) -> CGFloat {
        let delta = newDocHeight - baselineDocHeight
        guard delta > geometryEpsilon else { return baselineOriginY }
        return isFlipped ? (baselineOriginY + delta) : baselineOriginY
    }

    /// Resolves target scroll origin and pinned state after older content is prepended above the viewport.
    /// - When the user was already unpinned, preserves their exact visual anchor without jumping.
    /// - When the user was pinned to bottom (e.g. tall viewport with `scrollableHeight <= 0.5`, or
    ///   clicking "Load earlier" while near bottom), shifts just far enough above bottom to reveal the
    ///   newly loaded earlier messages and detach auto-follow so streaming updates do not yank them back.
    static func resolvePrepend(
        baseline: PrependBaseline,
        newMetrics: FeedScrollMetrics,
        detachThreshold: CGFloat = defaultDetachThreshold
    ) -> PrependResolution {
        guard newMetrics.scrollableHeight > geometryEpsilon else {
            return PrependResolution(
                targetOriginY: newMetrics.bottomOriginY,
                isPinnedToBottom: true,
                stillFitsViewport: true
            )
        }
        let anchoredY = prependAdjustedOriginY(
            baselineOriginY: baseline.originY,
            baselineDocHeight: baseline.docHeight,
            newDocHeight: newMetrics.documentHeight,
            isFlipped: baseline.isFlipped
        )
        let clampedY: CGFloat
        if newMetrics.isFlipped {
            clampedY = min(max(anchoredY, newMetrics.topOriginY), newMetrics.bottomOriginY)
        } else {
            clampedY = min(max(anchoredY, newMetrics.bottomOriginY), newMetrics.topOriginY)
        }
        guard baseline.wasPinnedToBottom else {
            return PrependResolution(
                targetOriginY: clampedY,
                isPinnedToBottom: false,
                stillFitsViewport: false
            )
        }
        let distFromBottom = newMetrics.isFlipped
            ? (newMetrics.bottomOriginY - clampedY)
            : (clampedY - newMetrics.bottomOriginY)
        if distFromBottom <= detachThreshold + geometryEpsilon {
            let reveal = max(detachThreshold + 24, baseline.minUnpinReveal)
            let targetY: CGFloat
            if newMetrics.isFlipped {
                targetY = max(newMetrics.topOriginY, newMetrics.bottomOriginY - reveal)
            } else {
                targetY = min(newMetrics.topOriginY, newMetrics.bottomOriginY + reveal)
            }
            return PrependResolution(
                targetOriginY: targetY,
                isPinnedToBottom: false,
                stillFitsViewport: false
            )
        }
        return PrependResolution(
            targetOriginY: clampedY,
            isPinnedToBottom: false,
            stillFitsViewport: false
        )
    }

    /// True when an upward wheel/trackpad gesture cannot scroll further via AppKit bounds changes
    /// (content fits inside viewport, scrollable range is too small to exceed `detachThreshold`, or
    /// viewport is already clamped at the top edge) and must trigger older-history loading directly.
    static func shouldLoadOlderOnUpwardScroll(
        metrics: FeedScrollMetrics,
        detachThreshold: CGFloat = defaultDetachThreshold
    ) -> Bool {
        if metrics.scrollableHeight <= detachThreshold + geometryEpsilon {
            return true
        }
        return distanceFromTop(metrics: metrics) <= 1.0
    }

    /// Distance in points from the top edge of the document to the current viewport top.
    static func distanceFromTop(metrics: FeedScrollMetrics) -> CGFloat {
        guard metrics.scrollableHeight > geometryEpsilon else { return 0 }
        if metrics.isFlipped {
            return max(0, metrics.scrollOriginY - metrics.topOriginY)
        } else {
            return max(0, metrics.topOriginY - metrics.scrollOriginY)
        }
    }

    /// Computes the scroll origin Y needed to bring a collapsed work-group header back near the top
    /// of the viewport (`topPadding` below the visible top edge). Returns `nil` when the header's
    /// top edge is already visible inside the viewport or the document fits without scrolling.
    static func collapsedHeaderRevealOriginY(
        headerMinYInClip: CGFloat,
        headerMaxYInClip: CGFloat,
        metrics: FeedScrollMetrics,
        topPadding: CGFloat = 8
    ) -> CGFloat? {
        guard metrics.scrollableHeight > geometryEpsilon else { return nil }
        if metrics.isFlipped {
            let visibleTop = metrics.scrollOriginY + metrics.topInset
            guard headerMinYInClip < visibleTop - geometryEpsilon else { return nil }
            let desired = headerMinYInClip - topPadding - metrics.topInset
            return min(max(desired, metrics.topOriginY), metrics.bottomOriginY)
        } else {
            let visibleTop = metrics.scrollOriginY + metrics.viewportHeight - metrics.topInset
            guard headerMaxYInClip > visibleTop + geometryEpsilon else { return nil }
            let desired = headerMaxYInClip + topPadding + metrics.topInset - metrics.viewportHeight
            return min(max(desired, metrics.bottomOriginY), metrics.topOriginY)
        }
    }

    /// Called when the user explicitly requests jumping to the bottom (clicking Latest or sending).
    mutating func requestPinToBottom(current metrics: FeedScrollMetrics?) -> Action {
        isPinnedToBottom = true
        isLiveScrolling = false
        if let metrics {
            lastMetrics = metrics
            return .pinToBottom(metrics.bottomOriginY)
        }
        return .none
    }

    /// Called when the feed switches to a different session.
    mutating func resetForSession() {
        isPinnedToBottom = true
        isLiveScrolling = false
        isAnimatingToBottom = false
        lastMetrics = nil
    }

    /// Called on `NSScrollView.willStartLiveScrollNotification`.
    mutating func beginLiveScroll(metrics: FeedScrollMetrics) {
        isLiveScrolling = true
        isAnimatingToBottom = false
        lastMetrics = metrics
    }

    /// Called on `NSScrollView.didEndLiveScrollNotification`.
    mutating func endLiveScroll(metrics: FeedScrollMetrics) -> Action {
        isLiveScrolling = false
        lastMetrics = metrics
        if metrics.scrollableHeight <= Self.geometryEpsilon || metrics.distanceFromBottom <= reattachThreshold {
            isPinnedToBottom = true
            if abs(metrics.distanceFromBottom) > Self.geometryEpsilon {
                return .pinToBottom(metrics.bottomOriginY)
            }
        }
        return .none
    }

    /// Called when `documentView.frame` or `clipView.frame` changes (content growth/shrink, resize, etc.).
    mutating func handleLayoutChange(metrics: FeedScrollMetrics) -> Action {
        lastMetrics = metrics
        if metrics.scrollableHeight <= Self.geometryEpsilon {
            isPinnedToBottom = true
            if abs(metrics.scrollOriginY - metrics.bottomOriginY) > Self.geometryEpsilon {
                return .pinToBottom(metrics.bottomOriginY)
            }
            return .none
        }
        if isPinnedToBottom {
            guard !isLiveScrolling else { return .none }
            if abs(metrics.scrollOriginY - metrics.bottomOriginY) > Self.geometryEpsilon {
                return .pinToBottom(metrics.bottomOriginY)
            }
            return .none
        } else {
            // While unpinned, never yank the user down on growth. Only re-pin if content shrank
            // so much that AppKit clamped the viewport all the way to the very bottom.
            if metrics.distanceFromBottom <= Self.geometryEpsilon {
                isPinnedToBottom = true
            }
            return .none
        }
    }

    /// Called on `NSView.boundsDidChangeNotification` on `clipView` (when not suppressed by programmatic scroll).
    mutating func handleBoundsChange(metrics: FeedScrollMetrics) -> Action {
        defer { lastMetrics = metrics }

        if isAnimatingToBottom && !isLiveScrolling {
            return .none
        }

        if metrics.scrollableHeight <= Self.geometryEpsilon {
            isPinnedToBottom = true
            return .none
        }

        guard let prev = lastMetrics else {
            if isPinnedToBottom && !isLiveScrolling && abs(metrics.scrollOriginY - metrics.bottomOriginY) > Self.geometryEpsilon {
                return .pinToBottom(metrics.bottomOriginY)
            }
            return .none
        }

        let sizeChanged = abs(metrics.documentHeight - prev.documentHeight) > Self.geometryEpsilon
            || abs(metrics.viewportHeight - prev.viewportHeight) > Self.geometryEpsilon
            || abs(metrics.topInset - prev.topInset) > Self.geometryEpsilon
            || abs(metrics.bottomInset - prev.bottomInset) > Self.geometryEpsilon

        let movedUp = metrics.upwardDelta(from: prev) > Self.geometryEpsilon
        let movedDown = metrics.downwardDelta(from: prev) > Self.geometryEpsilon

        if isPinnedToBottom {
            if isLiveScrolling {
                if metrics.distanceFromBottom > detachThreshold {
                    isPinnedToBottom = false
                }
                return .none
            }
            if sizeChanged {
                // Content or viewport resized (not a user scroll): stay pinned and realign to the new bottom.
                if abs(metrics.scrollOriginY - metrics.bottomOriginY) > Self.geometryEpsilon {
                    return .pinToBottom(metrics.bottomOriginY)
                }
                return .none
            }
            // Non-live scroll (discrete mouse wheel, scrollbar drag, Page Up): detach only on genuine upward movement.
            if movedUp && metrics.distanceFromBottom > detachThreshold {
                isPinnedToBottom = false
            } else if !movedUp && abs(metrics.scrollOriginY - metrics.bottomOriginY) > Self.geometryEpsilon {
                // Keep pinned to true bottom if an external scroll call stopped slightly short.
                return .pinToBottom(metrics.bottomOriginY)
            }
            return .none
        } else {
            // Unpinned (user is reading history): re-pin once the user scrolls back to the bottom.
            if (isLiveScrolling || movedDown) && metrics.distanceFromBottom <= reattachThreshold {
                isPinnedToBottom = true
            } else if sizeChanged && metrics.distanceFromBottom <= Self.geometryEpsilon {
                isPinnedToBottom = true
            }
            return .none
        }
    }
}

/// Bridges SwiftUI's `ScrollView` in `AgentSessionFeedView` to its underlying AppKit `NSScrollView`
/// for exact bottom alignment, layout-change pinning, and reliable user-scroll auto-follow control.
@MainActor final class AgentFeedScrollController: ObservableObject {
    @Published private(set) var isPinnedToBottom: Bool = true

    /// Set by the feed view when older windowed turns/blocks exist above the current viewport.
    var hasMoreOlderContent: Bool = false
    /// Latest measured panel height (non-published so resizes don't invalidate the feed body unless needed).
    var panelHeight: CGFloat = 680
    /// Invoked when the user scrolls near the top while unpinned and `hasMoreOlderContent` is true.
    var onNearTop: (() -> Void)?

    private var state = AgentFeedScrollState()
    private weak var scrollView: NSScrollView?
    private weak var observedClipView: NSClipView?
    private weak var observedDocumentView: NSView?
    private var observers: [NSObjectProtocol] = []
    private var scrollWheelMonitor: Any?
    private var suppressBoundsObservation = 0
    fileprivate(set) var timelineGeneration = 0
    private struct CollapsedHeaderReveal {
        weak var headerView: NSView?
        var topPadding: CGFloat
        var baselineDocHeight: CGFloat
        var generation: Int
    }

    private var animationGeneration = 0
    private var prependGeneration = 0
    private var headerRevealGeneration = 0
    private var pendingPostLayoutPin = false
    var readingRow: FeedReadingRow?
    private var pendingRestoreAnchor: FeedScrollAnchor?
    private var prependBaseline: AgentFeedScrollState.PrependBaseline?
    private var pendingCollapsedHeaderReveal: CollapsedHeaderReveal?
    private var nearTopLoadInFlight = false
    private var upwardWheelAccumulator: CGFloat = 0
    private static let nearTopThreshold: CGFloat = 120
    private static let preciseWheelTriggerThreshold: CGFloat = 6

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        if let scrollWheelMonitor {
            NSEvent.removeMonitor(scrollWheelMonitor)
        }
    }

    func attach(to scrollView: NSScrollView) {
        let clipView = scrollView.contentView
        let documentView = scrollView.documentView
        let needsRewire = (self.scrollView !== scrollView)
            || (self.observedClipView !== clipView)
            || (self.observedDocumentView !== documentView)
        guard needsRewire else { return }

        detachObservers()
        self.scrollView = scrollView
        self.observedClipView = clipView
        self.observedDocumentView = documentView

        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        documentView?.postsFrameChangedNotifications = true

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onClipBoundsChanged() }
        })
        observers.append(center.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onLayoutChanged() }
        })
        if let documentView {
            observers.append(center.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: documentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onLayoutChanged() }
            })
        }
        observers.append(center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onWillStartLiveScroll() }
        })
        observers.append(center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onDidEndLiveScroll() }
        })
        if scrollWheelMonitor == nil {
            scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.handleScrollWheel(event) }
                return event
            }
        }

        // Initial attach: align immediately and once after the first SwiftUI layout commit.
        onLayoutChanged()
        schedulePostLayoutPin()
    }

    /// Re-attaches if SwiftUI swapped `documentView` and ensures pinned state stays aligned after state updates.
    func noteContentMayChange() {
        if let scrollView {
            attach(to: scrollView)
        }
        guard state.isPinnedToBottom, prependBaseline == nil, pendingCollapsedHeaderReveal == nil else { return }
        onLayoutChanged()
        schedulePostLayoutPin()
    }

    /// Arms a one-shot scroll adjustment before collapsing an expanded work group via its guide rail.
    /// If the group header is scrolled above the visible viewport, collapsing brings the header back
    /// near the top of the viewport once layout settles instead of leaving the user in unrelated rows.
    func prepareRevealCollapsedHeader(_ headerView: NSView, topPadding: CGFloat = 8) {
        if let sv = headerView.enclosingScrollView {
            attach(to: sv)
        }
        guard let scrollView, let metrics = currentMetrics() else { return }
        let clip = scrollView.contentView
        let rectInClip = headerView.convert(headerView.bounds, to: clip)
        guard AgentFeedScrollState.collapsedHeaderRevealOriginY(
            headerMinYInClip: rectInClip.minY,
            headerMaxYInClip: rectInClip.maxY,
            metrics: metrics,
            topPadding: topPadding
        ) != nil else {
            return
        }

        headerRevealGeneration += 1
        let gen = headerRevealGeneration
        animationGeneration += 1
        state.isAnimatingToBottom = false
        pendingCollapsedHeaderReveal = CollapsedHeaderReveal(
            headerView: headerView,
            topPadding: topPadding,
            baselineDocHeight: metrics.documentHeight,
            generation: gen
        )

        // Fallback when collapsing does not shrink document height (e.g. every row remains surfaced)
        // or layout settles without a subsequent document-frame change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.pendingCollapsedHeaderReveal?.generation == gen else { return }
            if let scrollView = self.scrollView {
                scrollView.layoutSubtreeIfNeeded()
            }
            self.resolveCollapsedHeaderReveal()
        }
    }

    func resetForNewSession() {
        animationGeneration += 1
        prependGeneration += 1
        headerRevealGeneration += 1
        pendingRestoreAnchor = nil
        prependBaseline = nil
        pendingCollapsedHeaderReveal = nil
        nearTopLoadInFlight = false
        upwardWheelAccumulator = 0
        state.resetForSession()
        publishPinnedState()
        onLayoutChanged()
        schedulePostLayoutPin()
    }

    /// Between sessions the timeline is absent. Don't let a queued restore
    /// consume the incoming anchor on a scroll view that's being torn down.
    func detachTimeline() {
        timelineGeneration += 1
        headerRevealGeneration += 1
        pendingCollapsedHeaderReveal = nil
        if let metrics = currentMetrics() { state.lastMetrics = metrics }
        detachObservers()
        scrollView = nil
        observedClipView = nil
        observedDocumentView = nil
        hasMoreOlderContent = false
        onNearTop = nil
    }

    func captureAnchor() -> FeedScrollAnchor {
        if let pendingRestoreAnchor { return pendingRestoreAnchor }
        if let metrics = currentMetrics() ?? state.lastMetrics {
            return FeedScrollAnchor(
                isPinnedToBottom: state.isPinnedToBottom,
                scrollOriginY: metrics.scrollOriginY,
                distanceFromBottom: metrics.distanceFromBottom,
                documentHeight: metrics.documentHeight,
                row: state.isPinnedToBottom ? nil : readingRow
            )
        }
        return FeedScrollAnchor(
            isPinnedToBottom: state.isPinnedToBottom,
            scrollOriginY: 0,
            distanceFromBottom: 0,
            documentHeight: 0
        )
    }

    func adjustReadingPosition(by offset: CGFloat) {
        guard let metrics = currentMetrics(), !state.isLiveScrolling else { return }
        state.isPinnedToBottom = false
        pendingRestoreAnchor = nil
        let target = metrics.scrollOriginY + (metrics.isFlipped ? offset : -offset)
        applyScroll(toY: min(max(target, min(metrics.topOriginY, metrics.bottomOriginY)),
                             max(metrics.topOriginY, metrics.bottomOriginY)))
        publishPinnedState()
    }

    func restoreAnchor(_ anchor: FeedScrollAnchor?) {
        readingRow = nil
        animationGeneration += 1
        prependGeneration += 1
        headerRevealGeneration += 1
        prependBaseline = nil
        pendingCollapsedHeaderReveal = nil
        nearTopLoadInFlight = false
        upwardWheelAccumulator = 0
        guard let anchor, !anchor.isPinnedToBottom else {
            resetForNewSession()
            return
        }
        state.isPinnedToBottom = false
        state.isLiveScrolling = false
        state.isAnimatingToBottom = false
        state.lastMetrics = nil
        pendingRestoreAnchor = anchor
        publishPinnedState()
        schedulePostLayoutRestore()
    }

    /// Captures the current scroll geometry before prepending older history blocks so the
    /// next layout pass preserves the user's exact viewport position (or detaches cleanly from
    /// bottom when loading from a short/pinned viewport).
    func prepareForPrepend() {
        guard let metrics = currentMetrics() else { return }
        let wasPinned = state.isPinnedToBottom
        prependGeneration += 1
        let gen = prependGeneration
        headerRevealGeneration += 1
        pendingCollapsedHeaderReveal = nil
        animationGeneration += 1
        state.isAnimatingToBottom = false
        // Pause auto-pinning immediately so any queued post-layout pin cannot yank back to bottom
        // before the prepended blocks lay out; published once layout settles in `onLayoutChanged`.
        state.isPinnedToBottom = false
        prependBaseline = AgentFeedScrollState.PrependBaseline(
            originY: metrics.scrollOriginY,
            docHeight: metrics.documentHeight,
            viewportHeight: metrics.viewportHeight,
            scrollableHeight: metrics.scrollableHeight,
            isFlipped: metrics.isFlipped,
            wasPinnedToBottom: wasPinned
        )
        nearTopLoadInFlight = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            guard let self, self.prependGeneration == gen else { return }
            let baseline = self.prependBaseline
            self.nearTopLoadInFlight = false
            self.prependBaseline = nil
            if let baseline, let latest = self.currentMetrics() {
                if latest.scrollableHeight <= 0.5 || (baseline.wasPinnedToBottom && latest.distanceFromBottom <= 0.5) {
                    self.state.isPinnedToBottom = true
                }
            }
            self.publishPinnedState()
        }
    }

    /// Handles an AppKit `.scrollWheel` event targeting this feed's scroll view.
    func handleScrollWheel(_ event: NSEvent) {
        guard hasMoreOlderContent,
              !nearTopLoadInFlight,
              let scrollView,
              let window = scrollView.window,
              event.window === window,
              !scrollView.isHiddenOrHasHiddenAncestor else {
            return
        }
        let localPoint = scrollView.convert(event.locationInWindow, from: nil)
        guard scrollView.bounds.contains(localPoint) else { return }
        handleScrollWheelEvent(
            deltaY: event.scrollingDeltaY,
            deltaX: event.scrollingDeltaX,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            phase: event.phase,
            momentumPhase: event.momentumPhase
        )
    }

    /// Processes normalized scroll wheel deltas so upward scroll gestures can load older history even
    /// when `scrollableHeight <= detachThreshold` (e.g. tall window) or already clamped at the top edge.
    func handleScrollWheelEvent(
        deltaY: CGFloat,
        deltaX: CGFloat = 0,
        hasPreciseDeltas: Bool,
        phase: NSEvent.Phase = [],
        momentumPhase: NSEvent.Phase = []
    ) {
        if phase == .ended || phase == .cancelled {
            upwardWheelAccumulator = 0
            return
        }
        guard hasMoreOlderContent, !nearTopLoadInFlight else {
            upwardWheelAccumulator = 0
            return
        }
        // Ignore passive trackpad momentum so one flick does not chain-load all earlier history.
        if !momentumPhase.isEmpty {
            return
        }
        // Ignore downward or predominantly horizontal scrolling.
        guard deltaY > 0, abs(deltaY) >= abs(deltaX) else {
            if deltaY < 0 { upwardWheelAccumulator = 0 }
            return
        }
        guard let metrics = currentMetrics(),
              AgentFeedScrollState.shouldLoadOlderOnUpwardScroll(
                  metrics: metrics,
                  detachThreshold: state.detachThreshold
              ) else {
            upwardWheelAccumulator = 0
            return
        }
        if hasPreciseDeltas {
            upwardWheelAccumulator += deltaY
            guard upwardWheelAccumulator >= Self.preciseWheelTriggerThreshold else { return }
        }
        upwardWheelAccumulator = 0
        prepareForPrepend()
        onNearTop?()
    }

    func scrollToBottom(animated: Bool) {
        if let scrollView {
            attach(to: scrollView)
        }
        prependGeneration += 1
        headerRevealGeneration += 1
        prependBaseline = nil
        pendingCollapsedHeaderReveal = nil
        nearTopLoadInFlight = false
        upwardWheelAccumulator = 0
        let metrics = currentMetrics()
        let action = state.requestPinToBottom(current: metrics)
        publishPinnedState()

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch action {
        case .pinToBottom(let targetY):
            if shouldAnimate {
                animateScroll(toY: targetY)
            } else {
                applyScroll(toY: targetY)
            }
        case .none:
            schedulePostLayoutPin()
        }
    }

    // MARK: - Private

    private func detachObservers() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
    }

    private func currentMetrics() -> FeedScrollMetrics? {
        guard let scrollView, let doc = scrollView.documentView else { return nil }
        let clip = scrollView.contentView
        let docFrame = doc.frame
        let clipBounds = clip.bounds
        let insets = clip.contentInsets
        return FeedScrollMetrics(
            documentMinY: docFrame.minY,
            documentHeight: docFrame.height,
            viewportHeight: clipBounds.height,
            scrollOriginY: clipBounds.origin.y,
            topInset: insets.top,
            bottomInset: insets.bottom,
            isFlipped: doc.isFlipped
        )
    }

    private func publishPinnedState() {
        if isPinnedToBottom != state.isPinnedToBottom {
            isPinnedToBottom = state.isPinnedToBottom
        }
    }

    private func onWillStartLiveScroll() {
        animationGeneration += 1
        headerRevealGeneration += 1
        pendingCollapsedHeaderReveal = nil
        guard let metrics = currentMetrics() else { return }
        state.beginLiveScroll(metrics: metrics)
        publishPinnedState()
    }

    private func onDidEndLiveScroll() {
        guard let metrics = currentMetrics() else { return }
        if prependBaseline != nil {
            state.isLiveScrolling = false
            state.lastMetrics = metrics
            return
        }
        let action = state.endLiveScroll(metrics: metrics)
        publishPinnedState()
        if case .pinToBottom(let y) = action {
            applyScroll(toY: y)
        }
    }

    private func onLayoutChanged() {
        if let scrollView, scrollView.documentView !== observedDocumentView {
            attach(to: scrollView)
            return
        }
        guard let metrics = currentMetrics() else { return }

        if let baseline = prependBaseline {
            let delta = metrics.documentHeight - baseline.docHeight
            if delta > 0.5 {
                let resolution = AgentFeedScrollState.resolvePrepend(
                    baseline: baseline,
                    newMetrics: metrics,
                    detachThreshold: state.detachThreshold
                )
                nearTopLoadInFlight = false
                if resolution.stillFitsViewport {
                    var updated = baseline
                    updated.docHeight = metrics.documentHeight
                    updated.originY = resolution.targetOriginY
                    updated.scrollableHeight = metrics.scrollableHeight
                    prependBaseline = updated
                } else {
                    prependBaseline = nil
                }
                state.isPinnedToBottom = resolution.isPinnedToBottom
                publishPinnedState()
                applyScroll(toY: resolution.targetOriginY)
                return
            }
            return
        }

        if let reveal = pendingCollapsedHeaderReveal {
            if metrics.documentHeight < reveal.baselineDocHeight - 0.5 {
                resolveCollapsedHeaderReveal()
            }
            return
        }

        if let anchor = pendingRestoreAnchor {
            pendingRestoreAnchor = nil
            let clampedY: CGFloat
            if metrics.isFlipped {
                clampedY = min(max(anchor.scrollOriginY, metrics.topOriginY), metrics.bottomOriginY)
            } else {
                clampedY = min(max(anchor.scrollOriginY, metrics.bottomOriginY), metrics.topOriginY)
            }
            applyScroll(toY: clampedY)
            return
        }

        let action = state.handleLayoutChange(metrics: metrics)
        publishPinnedState()
        if case .pinToBottom(let y) = action {
            animationGeneration += 1
            applyScroll(toY: y)
        }
    }

    private func onClipBoundsChanged() {
        guard suppressBoundsObservation == 0 else { return }
        guard let metrics = currentMetrics() else { return }
        if prependBaseline != nil && nearTopLoadInFlight {
            state.lastMetrics = metrics
            return
        }
        if pendingCollapsedHeaderReveal != nil {
            state.lastMetrics = metrics
            return
        }
        let action = state.handleBoundsChange(metrics: metrics)
        publishPinnedState()
        if case .pinToBottom(let y) = action {
            applyScroll(toY: y)
        }
        if !state.isPinnedToBottom,
           hasMoreOlderContent,
           !nearTopLoadInFlight,
           metrics.scrollableHeight > 0.5,
           AgentFeedScrollState.distanceFromTop(metrics: metrics) <= Self.nearTopThreshold {
            prepareForPrepend()
            onNearTop?()
        }
    }

    private func applyScroll(toY targetY: CGFloat) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let targetOrigin = NSPoint(x: clip.bounds.origin.x, y: targetY)
        suppressBoundsObservation += 1
        defer { suppressBoundsObservation -= 1 }
        if state.isAnimatingToBottom {
            state.isAnimatingToBottom = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                clip.animator().setBoundsOrigin(targetOrigin)
            }
        }
        clip.scroll(to: targetOrigin)
        scrollView.reflectScrolledClipView(clip)
        if let refreshed = currentMetrics() {
            state.lastMetrics = refreshed
        }
    }

    private func animateScroll(toY targetY: CGFloat) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let targetOrigin = NSPoint(x: clip.bounds.origin.x, y: targetY)
        animationGeneration += 1
        let gen = animationGeneration
        state.isAnimatingToBottom = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            clip.animator().setBoundsOrigin(targetOrigin)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationGeneration == gen else { return }
                self.state.isAnimatingToBottom = false
                if self.state.isPinnedToBottom, let latest = self.currentMetrics() {
                    self.applyScroll(toY: latest.bottomOriginY)
                }
            }
        })
    }

    private func schedulePostLayoutRestore() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let anchor = self.pendingRestoreAnchor else { return }
            if let scrollView = self.scrollView {
                self.attach(to: scrollView)
                scrollView.layoutSubtreeIfNeeded()
            }
            if let metrics = self.currentMetrics() {
                self.pendingRestoreAnchor = nil
                let clampedY: CGFloat
                if metrics.isFlipped {
                    clampedY = min(max(anchor.scrollOriginY, metrics.topOriginY), metrics.bottomOriginY)
                } else {
                    clampedY = min(max(anchor.scrollOriginY, metrics.bottomOriginY), metrics.topOriginY)
                }
                self.applyScroll(toY: clampedY)
            }
        }
    }

    private func resolveCollapsedHeaderReveal() {
        guard let reveal = pendingCollapsedHeaderReveal else { return }
        pendingCollapsedHeaderReveal = nil
        guard let scrollView, let headerView = reveal.headerView,
              headerView.enclosingScrollView === scrollView,
              let metrics = currentMetrics() else {
            return
        }
        let clip = scrollView.contentView
        let rectInClip = headerView.convert(headerView.bounds, to: clip)
        if let targetY = AgentFeedScrollState.collapsedHeaderRevealOriginY(
            headerMinYInClip: rectInClip.minY,
            headerMaxYInClip: rectInClip.maxY,
            metrics: metrics,
            topPadding: reveal.topPadding
        ) {
            applyScroll(toY: targetY)
            if let refreshed = currentMetrics() {
                state.isPinnedToBottom = refreshed.scrollableHeight <= 0.5 || refreshed.distanceFromBottom <= 0.5
                publishPinnedState()
            }
        } else {
            let action = state.handleLayoutChange(metrics: metrics)
            publishPinnedState()
            if case .pinToBottom(let y) = action {
                applyScroll(toY: y)
            }
        }
    }

    private func schedulePostLayoutPin() {
        guard !pendingPostLayoutPin else { return }
        pendingPostLayoutPin = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingPostLayoutPin = false
            guard self.state.isPinnedToBottom, !self.state.isLiveScrolling,
                  self.prependBaseline == nil, self.pendingCollapsedHeaderReveal == nil else { return }
            if let scrollView = self.scrollView {
                self.attach(to: scrollView)
                scrollView.layoutSubtreeIfNeeded()
            }
            if let metrics = self.currentMetrics() {
                let action = self.state.handleLayoutChange(metrics: metrics)
                self.publishPinnedState()
                if case .pinToBottom(let y) = action {
                    self.applyScroll(toY: y)
                }
            }
        }
    }
}

/// Zero-size helper embedded inside the feed `ScrollView` to locate and attach to its `NSScrollView`.
struct AgentFeedScrollAttachView: NSViewRepresentable {
    let controller: AgentFeedScrollController
    private let generation: Int

    init(controller: AgentFeedScrollController) {
        self.controller = controller
        self.generation = controller.timelineGeneration
    }

    func makeNSView(context: Context) -> ScrollAttachNSView {
        let view = ScrollAttachNSView()
        view.controller = controller
        view.generation = generation
        return view
    }

    func updateNSView(_ nsView: ScrollAttachNSView, context: Context) {
        nsView.controller = controller
        nsView.generation = generation
        nsView.attachIfPossible()
    }

    final class ScrollAttachNSView: NSView {
        weak var controller: AgentFeedScrollController?
        var generation = 0

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfPossible()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfPossible()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func attachIfPossible() {
            // AppKit may send another move callback while tearing down the
            // previous scroll view, after the incoming anchor was restored.
            guard let controller, controller.timelineGeneration == generation,
                  let scrollView = enclosingScrollView else { return }
            controller.attach(to: scrollView)
        }
    }
}
