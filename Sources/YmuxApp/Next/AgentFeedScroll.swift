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

    /// Distance in points from the top edge of the document to the current viewport top.
    static func distanceFromTop(metrics: FeedScrollMetrics) -> CGFloat {
        guard metrics.scrollableHeight > geometryEpsilon else { return 0 }
        if metrics.isFlipped {
            return max(0, metrics.scrollOriginY - metrics.topOriginY)
        } else {
            return max(0, metrics.topOriginY - metrics.scrollOriginY)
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
    private var suppressBoundsObservation = 0
    private var animationGeneration = 0
    private var pendingPostLayoutPin = false
    private var pendingRestoreAnchor: FeedScrollAnchor?
    private var prependBaseline: (originY: CGFloat, docHeight: CGFloat, isFlipped: Bool)?
    private var nearTopLoadInFlight = false
    private static let nearTopThreshold: CGFloat = 120

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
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

        // Initial attach: align immediately and once after the first SwiftUI layout commit.
        onLayoutChanged()
        schedulePostLayoutPin()
    }

    /// Re-attaches if SwiftUI swapped `documentView` and ensures pinned state stays aligned after state updates.
    func noteContentMayChange() {
        if let scrollView {
            attach(to: scrollView)
        }
        guard state.isPinnedToBottom else { return }
        onLayoutChanged()
        schedulePostLayoutPin()
    }

    func resetForNewSession() {
        animationGeneration += 1
        pendingRestoreAnchor = nil
        prependBaseline = nil
        nearTopLoadInFlight = false
        state.resetForSession()
        publishPinnedState()
        onLayoutChanged()
        schedulePostLayoutPin()
    }

    func captureAnchor() -> FeedScrollAnchor {
        if let metrics = currentMetrics() {
            return FeedScrollAnchor(
                isPinnedToBottom: state.isPinnedToBottom,
                scrollOriginY: metrics.scrollOriginY,
                distanceFromBottom: metrics.distanceFromBottom,
                documentHeight: metrics.documentHeight
            )
        }
        return FeedScrollAnchor(
            isPinnedToBottom: state.isPinnedToBottom,
            scrollOriginY: 0,
            distanceFromBottom: 0,
            documentHeight: 0
        )
    }

    func restoreAnchor(_ anchor: FeedScrollAnchor?) {
        animationGeneration += 1
        prependBaseline = nil
        nearTopLoadInFlight = false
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
    /// next layout pass preserves the user's exact viewport position.
    func prepareForPrepend() {
        guard let metrics = currentMetrics() else { return }
        prependBaseline = (metrics.scrollOriginY, metrics.documentHeight, metrics.isFlipped)
        nearTopLoadInFlight = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.nearTopLoadInFlight = false
            self.prependBaseline = nil
        }
    }

    func scrollToBottom(animated: Bool) {
        if let scrollView {
            attach(to: scrollView)
        }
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
        guard let metrics = currentMetrics() else { return }
        state.beginLiveScroll(metrics: metrics)
        publishPinnedState()
    }

    private func onDidEndLiveScroll() {
        guard let metrics = currentMetrics() else { return }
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
                let targetY = AgentFeedScrollState.prependAdjustedOriginY(
                    baselineOriginY: baseline.originY,
                    baselineDocHeight: baseline.docHeight,
                    newDocHeight: metrics.documentHeight,
                    isFlipped: baseline.isFlipped
                )
                prependBaseline = nil
                nearTopLoadInFlight = false
                applyScroll(toY: targetY)
                return
            }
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

    private func schedulePostLayoutPin() {
        guard !pendingPostLayoutPin else { return }
        pendingPostLayoutPin = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingPostLayoutPin = false
            guard self.state.isPinnedToBottom, !self.state.isLiveScrolling else { return }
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

    func makeNSView(context: Context) -> ScrollAttachNSView {
        let view = ScrollAttachNSView()
        view.controller = controller
        return view
    }

    func updateNSView(_ nsView: ScrollAttachNSView, context: Context) {
        nsView.controller = controller
        nsView.attachIfPossible()
    }

    final class ScrollAttachNSView: NSView {
        weak var controller: AgentFeedScrollController?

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
            guard let scrollView = enclosingScrollView else { return }
            controller?.attach(to: scrollView)
        }
    }
}
