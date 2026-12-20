import CoreGraphics

/// How the goal page's Needs-you panel fits its requests into the page (#490). On a laptop-height
/// page each request takes one line, or two when it's the only one or the panel is narrow, and the
/// rows scroll past a smaller share of the page; a tall page keeps up to three lines. Either way a cut-off request
/// opens in place, and the panel lists three requests before "Show N more".
struct NeedsYouLayout: Equatable {
    /// Pages shorter than this get the compact panel. A full-height window on a 16-inch MacBook
    /// (1,117 pt screen) leaves the page about 1,030 pt; an external monitor's window is taller.
    static let compactBelow: CGFloat = 1100
    /// Requests listed before "Show N more".
    static let listed = 3
    /// A compact panel narrower than this gives each request two lines: one would show only a few words.
    static let narrowBelow: CGFloat = 480

    let compact: Bool
    /// Lines of a request before it's cut off.
    let lineLimit: Int
    /// The rows' height before they scroll inside the panel.
    let maxRowsHeight: CGFloat
    /// Between the panel's rows, and its padding above and below.
    let rowSpacing: CGFloat
    let verticalPadding: CGFloat

    /// `rows`: the requests and questions the panel lists; `width`: the panel's, inside its padding.
    init(pageHeight: CGFloat, rows: Int, width: CGFloat = .infinity) {
        compact = pageHeight < Self.compactBelow
        lineLimit = compact ? (rows > 1 && width >= Self.narrowBelow ? 1 : 2) : 3
        maxRowsHeight = compact ? max(96, pageHeight * 0.22) : max(120, pageHeight * 0.35)
        rowSpacing = compact ? 4 : 8
        verticalPadding = compact ? 8 : 12
    }

    struct Request {
        let lineLimit: Int?
        let showsChevron: Bool
        let textToggles: Bool
    }

    /// An expanded request is no longer measured as cut off. Keep its disclosure controls
    /// available until it is collapsed again.
    func request(cut: Bool, expanded: Bool) -> Request {
        let expandable = cut || expanded
        return Request(lineLimit: expanded ? nil : lineLimit, showsChevron: expandable, textToggles: compact && expandable)
    }

    /// The requests the panel lists out of `count`.
    static func listed(_ count: Int, showAll: Bool) -> Int { showAll ? count : min(count, listed) }
    /// The header's button that lists the rest, or nil when they all fit.
    static func moreButton(_ count: Int, showAll: Bool) -> String? {
        guard count > listed else { return nil }
        return showAll ? "Show fewer" : "Show \(count - listed) more"
    }
    /// Whether text that takes `full` points when shown whole was cut off at `shown` points.
    static func isCut(full: CGFloat, shown: CGFloat) -> Bool { full > shown + 1 }
}
