import AppKit
import SwiftUI
import YmuxCore

/// The workspace window's frame and pane widths, kept across restarts. The window
/// is an NSWindow hosting SwiftUI, so neither scene restoration nor SceneStorage
/// covers it: AppKit autosaves the frame, and the panes save their own widths.
/// Capture and probe runs (YMUX_CAPTURE_OUT) neither restore nor save, so their
/// screenshots stay reproducible and they don't overwrite the Dev app's layout.
@MainActor enum WorkspaceLayout {
    static let windowName = "ymuxWorkspace"
    static let sidebarKey = "nextSidebarWidth"
    /// The middle column's minimum width. When the window gets narrower (for example
    /// after moving to a smaller screen), the middle column shrinks before the sidebar
    /// and the agent panel, down to this; every page must fit in it (#226).
    static let detailMinWidth: CGFloat = 380
    static let inspectorKey = "nextInspectorWidth"
    static let sidebarShownKey = "nextSidebarShown"
    static var enabled: Bool { ProcessInfo.processInfo.environment["YMUX_CAPTURE_OUT"] == nil }

    /// Centres a first launch; afterwards puts the window back where it was, then
    /// shows it. AppKit moves a frame saved on a disconnected display back on screen.
    /// SwiftUI attaches the toolbar at the first layout and settles its height on
    /// the next turn, both keeping the content height; restoring before then would
    /// grow the saved frame by the toolbar's height on every launch.
    static func restore(_ window: NSWindow, then show: @escaping () -> Void) {
        window.center()
        window.layoutIfNeeded()
        DispatchQueue.main.async {
            if enabled { window.setFrameUsingName(windowName); window.setFrameAutosaveName(windowName) }
            show()
        }
    }

    /// The saved width of a pane, used as its ideal width at launch.
    static func width(_ key: String, default value: CGFloat, min: CGFloat) -> CGFloat {
        guard enabled else { return value }
        let saved = UserDefaults.standard.double(forKey: key)
        return saved > 0 ? Swift.max(min, saved) : value
    }

    static func save(_ width: CGFloat, _ key: String, min: CGFloat) {
        guard enabled, width >= min, abs(UserDefaults.standard.double(forKey: key) - width) >= 1 else { return }
        UserDefaults.standard.set(width.rounded(), forKey: key)
    }

    static var sidebarShown: Bool {
        get { !enabled || UserDefaults.standard.object(forKey: sidebarShownKey) as? Bool ?? true }
        set { if enabled { UserDefaults.standard.set(newValue, forKey: sidebarShownKey) } }
    }
}

extension View {
    /// Saves this pane's width under `key` once it has held for half a second, so
    /// a divider drag saves where it stops. Hiding or collapsing the pane removes
    /// this view, which cancels the wait: its animation's widths are never kept.
    func savesWidth(_ key: String, min: CGFloat) -> some View {
        background(GeometryReader { geometry in
            Color.clear.task(id: geometry.size.width) {
                let width = geometry.size.width
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { WorkspaceLayout.save(width, key, min: min) }
            }
        })
    }
}

/// Applies `PaneLayoutRule` to the workspace window (#161). The panes are two
/// AppKit split views under SwiftUI: the outer one holds the sidebar, the inner
/// one the middle and the agent panel. Left alone, both side panes keep their
/// widths in points and the middle takes every change in window width. While you
/// drag the window edge the agent panel keeps its share; when the width settles,
/// a width you've arranged before gets that arrangement back. What you arrange, a
/// divider drag or the window edge where you let go, is remembered against the
/// window's width once it settles (`PaneLayoutMemory`). Changes made by the
/// system, such as a display going away, are laid out but never remembered (#264).
@MainActor final class PaneLayoutKeeper {
    static let layoutsKey = "nextPaneLayouts"
    private weak var window: NSWindow?
    private var memory: PaneLayoutMemory
    /// The layout on screen when a window-edge drag started; its steps scale it.
    private var liveBase: (window: Double, layout: PaneLayout)?
    /// What the last window resize laid out. It's laid out again once the panes
    /// settle, in case AppKit or SwiftUI moved them afterwards (#264).
    private var expected: PaneLayout?
    /// You dragged a divider or the window edge since the panes last settled.
    private var arranged = false
    private var applying = false
    private var settleTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// Stops following a window that is no longer primary.
    func stop() { observers.forEach { NotificationCenter.default.removeObserver($0) }; observers = []; settleTask?.cancel() }
    init(window: NSWindow) {
        self.window = window
        var saved: [(width: Int, layout: PaneLayout)] = []
        if WorkspaceLayout.enabled, let data = UserDefaults.standard.data(forKey: Self.layoutsKey),
           let decoded = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = decoded.layouts.map { ($0.width, $0.layout) }
        }
        memory = PaneLayoutMemory(saved: saved)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.liveBase = self?.current().map { ($0.window, $0.layout) } }
        })
        observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowResized(final: !(self?.window?.inLiveResize ?? false), byEdge: false) }
        })
        observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowResized(final: true, byEdge: true) }
        })
        observers.append(center.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let split = note.object as? NSSplitView, split.window === self.window else { return }
                self.panesResized(dividerMoved: note.userInfo?["NSSplitViewDividerIndex"] != nil)
            }
        })
    }

    private struct Saved: Codable { var layouts: [Entry]; struct Entry: Codable { var width: Int; var layout: PaneLayout } }

    private func splits() -> (outer: NSSplitView, inner: NSSplitView)? {
        guard let root = window?.contentView?.superview else { return nil }
        func walk(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap(walk) }
        let all = walk(root).compactMap { $0 as? NSSplitView }.filter { $0.isVertical && $0.arrangedSubviews.count == 2 }
        guard let inner = all.first(where: { s in all.contains { $0 !== s && s.isDescendant(of: $0) } }),
              let outer = all.first(where: { $0 !== inner && inner.isDescendant(of: $0) }) else { return nil }
        return (outer, inner)
    }

    /// Sidebar and agent-panel widths now, or nil when the agent panel is hidden.
    private func current() -> (window: Double, layout: PaneLayout, sidebarShown: Bool)? {
        guard let window, let (outer, inner) = splits() else { return nil }
        let agent = inner.arrangedSubviews[1]
        guard !inner.isSubviewCollapsed(agent), !agent.isHidden, agent.frame.width > 1 else { return nil }
        let bar = outer.arrangedSubviews[0]
        let shown = !outer.isSubviewCollapsed(bar) && !bar.isHidden && bar.frame.width > 1
        let sidebar = shown ? Double(bar.frame.width) : (memory.base?.layout.sidebar ?? 0)
        return (Double(window.frame.width), PaneLayout(sidebar: sidebar, inspector: Double(agent.frame.width)), shown)
    }

    /// - Parameters:
    ///   - final: the width has settled: the end of a window-edge drag, or a resize
    ///     the system made (a display change, zoom), which the edge drag's steps aren't.
    ///   - byEdge: you let go of the window edge, so the result is your arrangement.
    private func windowResized(final: Bool, byEdge: Bool) {
        guard let now = current() else { return }
        let target: PaneLayout?
        if !final {
            guard let base = liveBase ?? memory.base else { return }
            target = PaneLayoutRule.layout(for: now.window, remembered: [:], previous: base, sidebarShown: now.sidebarShown)
        } else if byEdge {
            target = PaneLayoutRule.layout(for: now.window, remembered: memory.remembered, previous: liveBase ?? memory.base, sidebarShown: now.sidebarShown)
        } else {
            target = memory.layout(for: now.window, sidebarShown: now.sidebarShown)
        }
        if let target { apply(target, sidebarShown: now.sidebarShown) }
        guard final else { return }
        // A resize the system makes also drops a divider drag that hasn't settled:
        // what's on screen now is no longer what you arranged.
        expected = target; arranged = byEdge; liveBase = nil
        scheduleSettle()
    }

    private func panesResized(dividerMoved: Bool) {
        guard !applying, window?.inLiveResize != true else { return }
        // A divider you drag moves in NSSplitView's mouse tracking. Other changes,
        // such as SwiftUI laying the panes out again, are not your arrangement.
        if dividerMoved, NSApp.currentEvent?.type == .leftMouseDragged { arranged = true; expected = nil }
        scheduleSettle()
    }

    private func apply(_ layout: PaneLayout, sidebarShown: Bool) {
        guard let (outer, inner) = splits() else { return }
        applying = true; defer { applying = false }
        if sidebarShown, abs(outer.arrangedSubviews[0].frame.width - layout.sidebar) >= 1 { outer.setPosition(layout.sidebar, ofDividerAt: 0) }
        let position = inner.frame.width - inner.dividerThickness - layout.inspector
        if abs(inner.arrangedSubviews[1].frame.width - layout.inspector) >= 1 { inner.setPosition(position, ofDividerAt: 0) }
    }

    /// Settles once the panes have held still for half a second outside a live
    /// window resize, so what's kept is what you ended up with.
    private func scheduleSettle() {
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.window?.inLiveResize != true else { return }
            self.settle()
        }
    }

    private func settle() {
        defer { expected = nil; arranged = false }
        guard var now = current() else { return }
        if let expected, abs(now.layout.inspector - expected.inspector) >= 1 || (now.sidebarShown && abs(now.layout.sidebar - expected.sidebar) >= 1) {
            apply(expected, sidebarShown: now.sidebarShown)
            now = current() ?? now
        }
        guard memory.settled(window: now.window, layout: now.layout, arranged: arranged), WorkspaceLayout.enabled else { return }
        let saved = Saved(layouts: memory.saved.map { Saved.Entry(width: $0.width, layout: $0.layout) })
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.layoutsKey) }
    }
}
