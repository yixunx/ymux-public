import Foundation

/// Sidebar and agent-panel widths for one window width (#161).
public struct PaneLayout: Codable, Equatable {
    public var sidebar: Double
    public var inspector: Double
    public init(sidebar: Double, inspector: Double) { self.sidebar = sidebar; self.inspector = inspector }
}

/// What the panes do when the window's width changes (#161): a width you've
/// arranged before gets that arrangement back; a new width keeps the sidebar and
/// splits the rest between the middle and the agent panel in the proportion they
/// had, within each pane's minimum.
public enum PaneLayoutRule {
    public static let minSidebar = 220.0, minMiddle = 380.0, minInspector = 300.0
    /// Widths are remembered to the nearest 10 points.
    public static func key(_ width: Double) -> Int { Int((width / 10).rounded()) * 10 }

    /// - Parameters:
    ///   - previous: the window width and layout before the change.
    ///   - sidebarShown: a hidden sidebar takes no space, and its width is left alone.
    public static func layout(for width: Double, remembered: [Int: PaneLayout], previous: (window: Double, layout: PaneLayout)?, sidebarShown: Bool) -> PaneLayout? {
        let target: PaneLayout
        if let saved = remembered[key(width)] { target = saved }
        else if let previous {
            let rest = previous.window - (sidebarShown ? previous.layout.sidebar : 0)
            guard rest > 0 else { return nil }
            let share = previous.layout.inspector / rest
            target = PaneLayout(sidebar: previous.layout.sidebar, inspector: share * (width - (sidebarShown ? previous.layout.sidebar : 0)))
        } else { return nil }
        return clamped(target, width: width, sidebarShown: sidebarShown)
    }

    static func clamped(_ layout: PaneLayout, width: Double, sidebarShown: Bool) -> PaneLayout {
        var result = layout
        if sidebarShown { result.sidebar = min(max(minSidebar, result.sidebar), max(minSidebar, width - minMiddle - minInspector)) }
        let rest = width - (sidebarShown ? result.sidebar : 0)
        result.inspector = min(max(minInspector, result.inspector), max(minInspector, rest - minMiddle))
        return result
    }

    /// Keeps the most recently used widths, newest last.
    public static func remember(_ layout: PaneLayout, width: Double, in remembered: inout [Int: PaneLayout], order: inout [Int], limit: Int = 16) {
        let k = key(width)
        remembered[k] = layout
        order.removeAll { $0 == k }; order.append(k)
        while order.count > limit { remembered[order.removeFirst()] = nil }
    }

    /// Below this window width the three panes can't all have their minimums. The
    /// window's own minimum is wider, so only the system makes it this narrow, for
    /// example while a display is disconnected (#264).
    public static let minWindow = minSidebar + minMiddle + minInspector
}

/// The layouts the workspace window remembers (#161, #264). Only arrangements you
/// make are kept: a divider you drag, or the window edge when you let go of it. A
/// resize the system makes (a display change, zoom, launch) is laid out from them but
/// never changes them, so a display that goes away and comes back can't replace your
/// layout with the one the panes had while the window was elsewhere.
public struct PaneLayoutMemory {
    public private(set) var remembered: [Int: PaneLayout] = [:]
    /// Window widths, least recently arranged first.
    public private(set) var order: [Int] = []
    /// The layout you last arranged, or the one the window launched with, and its
    /// window width: the base for a width you haven't arranged.
    public private(set) var base: (window: Double, layout: PaneLayout)?

    /// - Parameter saved: remembered layouts by window width, least recent first.
    ///   Widths below `PaneLayoutRule.minWindow`, which earlier versions kept from
    ///   display changes, are dropped.
    public init(saved: [(width: Int, layout: PaneLayout)] = []) {
        for entry in saved where Double(entry.width) >= PaneLayoutRule.minWindow {
            PaneLayoutRule.remember(entry.layout, width: Double(entry.width), in: &remembered, order: &order)
        }
    }

    public var saved: [(width: Int, layout: PaneLayout)] { order.compactMap { k in remembered[k].map { (k, $0) } } }

    /// The layout for a window width the system set, or nil before the panes first settle.
    public func layout(for width: Double, sidebarShown: Bool) -> PaneLayout? {
        guard base != nil else { return nil }
        return PaneLayoutRule.layout(for: width, remembered: remembered, previous: base, sidebarShown: sidebarShown)
    }

    /// The panes have held still at `layout`. Returns true when the remembered
    /// layouts changed and should be saved.
    /// - Parameter arranged: you dragged a divider or the window edge since the last settle.
    public mutating func settled(window: Double, layout: PaneLayout, arranged: Bool) -> Bool {
        guard window >= PaneLayoutRule.minWindow else { return false }
        guard arranged else {
            if base == nil { base = (window, layout) }
            return false
        }
        base = (window, layout)
        PaneLayoutRule.remember(layout, width: window, in: &remembered, order: &order)
        return true
    }
}
