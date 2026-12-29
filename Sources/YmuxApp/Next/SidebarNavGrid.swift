import AppKit
import SwiftUI
import YmuxCore

/// Where the sidebar's top buttons go (#489), row by row: two neighbouring buttons share a row
/// when both fit half of it, and a button too wide for half a row takes the whole row. The
/// reserved widths leave room for a bold title and a one-digit count. A longer count
/// shortens the title instead of moving the buttons as the count changes.
enum SidebarNavLayout {
    /// Between the two buttons of a row.
    static let spacing: CGFloat = 4
    /// Every button's height, in a shared row or alone.
    static let buttonHeight: CGFloat = 26
    /// Between rows of buttons.
    static let rowSpacing: CGFloat = 4
    /// The grid's edges line up with the selected row's highlight (`SidebarRowView`).
    static let horizontalInset: CGFloat = 10

    /// A button's face, left to right: padding, icon, gap, title, at least `badgeGap`, badge,
    /// padding. The trailing padding is the smaller one, so a count sits close to the edge.
    static let leadingPadding: CGFloat = 5, trailingPadding: CGFloat = 4
    static let iconSize: CGFloat = 16, iconGap: CGFloat = 4, badgeGap: CGFloat = 3
    /// The tallest a symbol is drawn, about its height at the text's size.
    static let iconHeight: CGFloat = 13
    static let cornerRadius: CGFloat = 6

    struct Slot: Equatable {
        let row: Int
        let column: Int
        /// How many columns it covers: 2 for a button alone in its row.
        let span: Int
    }

    /// The rows for buttons whose natural widths are `natural`, in order. A run of buttons that
    /// each fit half a row pairs up from the start; an odd run leaves its widest button alone
    /// (the latest to fit as the sidebar widens, so the others keep their places), at a spot
    /// that leaves an even number on each side.
    static func rows(width: CGFloat, natural: [CGFloat], spacing: CGFloat = spacing) -> [[Int]] {
        let column = width.isFinite ? ((width - spacing) / 2).rounded(.down) : .infinity
        let fits = natural.map { $0.rounded(.up) <= column }
        var rows: [[Int]] = [], start = 0
        while start < natural.count {
            guard fits[start] else { rows.append([start]); start += 1; continue }
            var end = start
            while end < natural.count, fits[end] { end += 1 }
            var alone: Int?
            if (end - start) % 2 == 1 {
                for index in stride(from: start, to: end, by: 2) where alone.map({ natural[index] >= natural[$0] }) ?? true { alone = index }
            }
            var index = start
            while index < end {
                if index == alone { rows.append([index]); index += 1 } else { rows.append([index, index + 1]); index += 2 }
            }
            start = end
        }
        return rows
    }

    static func slots(width: CGFloat, natural: [CGFloat], spacing: CGFloat = spacing) -> [Slot] {
        var slots = [Slot?](repeating: nil, count: natural.count)
        for (row, members) in rows(width: width, natural: natural, spacing: spacing).enumerated() {
            for (column, index) in members.enumerated() { slots[index] = Slot(row: row, column: column, span: members.count == 1 ? 2 : 1) }
        }
        return slots.compactMap { $0 }
    }

    /// The buttons' height for `rows` rows, without the padding around the grid.
    static func height(rows: Int) -> CGFloat {
        rows == 0 ? 0 : CGFloat(rows) * buttonHeight + CGFloat(rows - 1) * rowSpacing
    }

    /// Each button's frame in a grid `width` wide. Whole points, so the borders stay sharp; the
    /// right button of a row takes the odd point.
    static func frames(width: CGFloat, natural: [CGFloat], spacing: CGFloat = spacing) -> [CGRect] {
        let left = ((width - spacing) / 2).rounded(.down)
        return slots(width: width, natural: natural, spacing: spacing).map { slot in
            let x = slot.column == 0 ? 0 : left + spacing
            let w = slot.span == 2 ? width : slot.column == 0 ? left : width - left - spacing
            return CGRect(x: x, y: CGFloat(slot.row) * (buttonHeight + rowSpacing), width: w, height: buttonHeight)
        }
    }
}

/// A stable measurement even when a count grows to two or more digits.
struct SidebarNavReservedWidth: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

/// The grid lays out each button at its reserved width.
struct SidebarNavGridLayout: Layout {
    static func natural(_ subviews: Subviews) -> [CGFloat] {
        subviews.map { $0[SidebarNavReservedWidth.self] }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = Self.natural(subviews)
        guard let width = proposal.width, width.isFinite else {
            // Ideally two columns as wide as the widest button, every button sharing a row.
            let widest = (natural.max() ?? 0).rounded(.up)
            let rows = SidebarNavLayout.rows(width: .infinity, natural: natural).count
            return CGSize(width: 2 * widest + SidebarNavLayout.spacing, height: SidebarNavLayout.height(rows: rows))
        }
        return CGSize(width: width, height: SidebarNavLayout.height(rows: SidebarNavLayout.rows(width: width, natural: natural).count))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, SidebarNavLayout.frames(width: bounds.width, natural: Self.natural(subviews))) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

/// A button's colors, from the theme's roles so every theme, light or dark, draws them in its
/// own palette. At rest a faint fill of the text color with the theme's border (`border(_:)`); hover and press
/// deepen the fill; the current page has the selected row's color, as a selected goal does,
/// and a border tinted with the focus color.
struct SidebarNavAppearance: Equatable {
    enum State: CaseIterable { case rest, hovered, pressed }
    /// Hex colors, as the theme gives them.
    let fill: String
    let stroke: String

    init(theme: WorkspaceTheme, selected: Bool, state: State) {
        let sidebar: String = theme.color(.sidebar), text: String = theme.color(.text)
        let border = Self.border(theme)
        if selected {
            let selection: String = theme.color(.selection), focus: String = theme.color(.focus)
            fill = state == .pressed ? WorkspaceTheme.mix(text, selection, 0.08) : selection
            stroke = WorkspaceTheme.mix(focus, selection, 0.5)
        } else {
            // Dark sidebars need a little more of the text color than light ones for the same step.
            let light = theme.isLight(sidebar)
            let amount: Double = switch state {
            case .rest: light ? 0.035 : 0.045
            case .hovered: light ? 0.065 : 0.095
            case .pressed: light ? 0.10 : 0.15
            }
            fill = WorkspaceTheme.mix(text, sidebar, amount)
            stroke = state == .rest ? border : WorkspaceTheme.mix(text, border, 0.12)
        }
    }

    /// The theme's border, or a little more of the text color where that border almost
    /// disappears on the sidebar (Kanagawa Lotus draws its borders that faintly).
    static func border(_ theme: WorkspaceTheme) -> String {
        let sidebar: String = theme.color(.sidebar), border: String = theme.color(.border)
        return WorkspaceTheme.contrast(border, sidebar) >= minimumBorderContrast ? border : WorkspaceTheme.mix(theme.color(.text), sidebar, 0.2)
    }
    static let minimumBorderContrast = 1.15

    var fillColor: Color { Color(nsColor: NSColor(themeHex: fill)) }
    var strokeColor: Color { Color(nsColor: NSColor(themeHex: stroke)) }
}

/// The count on the right of a button.
enum SidebarNavBadge: Equatable {
    case count(Int, WorkspaceTheme.Role, help: String?)

    /// A count's text: up to 99, then "99+".
    static func label(_ count: Int) -> String { count > 99 ? "99+" : String(count) }
    static let font = Font.caption.monospacedDigit()
    /// A count's width, in the AppKit font `font` stands for.
    static func width(_ count: Int) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
        return (label(count) as NSString).size(withAttributes: [.font: font]).width
    }
}

/// One button's face: icon, title and badge in the button's colors. The title gives way
/// first, with an ellipsis, so a count never covers it.
struct SidebarNavButtonFace: View {
    let title: String
    let symbol: String
    var emphasized = false
    var badge: SidebarNavBadge?
    let appearance: SidebarNavAppearance
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SidebarNavLayout.cornerRadius, style: .continuous)
        HStack(spacing: 0) {
            Color.clear.frame(width: SidebarNavLayout.iconSize, height: SidebarNavLayout.iconSize).overlay(
                // Scaled into the box, so wide symbols like Scheduled’s stay inside it.
                Image(systemName: symbol).resizable().scaledToFit()
                    .frame(width: SidebarNavLayout.iconSize, height: SidebarNavLayout.iconHeight)
                    .foregroundStyle(theme.secondaryTextColor))
                .padding(.trailing, SidebarNavLayout.iconGap)
            Text(title).fontWeight(emphasized ? .semibold : nil).foregroundStyle(theme.textColor)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: badge == nil ? 0 : SidebarNavLayout.badgeGap)
            switch badge {
            case .count(let count, let role, let help):
                Text(SidebarNavBadge.label(count)).font(SidebarNavBadge.font).foregroundStyle(theme.color(role))
                    .fixedSize().help(help ?? "")
            case nil: EmptyView()
            }
        }
        .padding(.leading, SidebarNavLayout.leadingPadding).padding(.trailing, SidebarNavLayout.trailingPadding)
        .frame(minHeight: 22, maxHeight: .infinity)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(appearance.fillColor))
        .overlay(shape.strokeBorder(appearance.strokeColor, lineWidth: 1))
        .contentShape(shape)
    }
}

/// A top button: its face in the state the pointer gives it. It shows the button's short
/// `label`; VoiceOver reads its full `title`.
struct SidebarNavButton: View {
    let nav: SidebarNav
    var emphasized = false
    var badge: SidebarNavBadge?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Style(title: nav.label, symbol: nav.symbol, emphasized: emphasized, badge: badge, selected: selected))
            .accessibilityLabel(nav.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private struct Style: ButtonStyle {
        let title: String, symbol: String, emphasized: Bool, badge: SidebarNavBadge?, selected: Bool
        func makeBody(configuration: Configuration) -> some View { Face(style: self, pressed: configuration.isPressed) }
    }

    private struct Face: View {
        let style: Style
        let pressed: Bool
        @State private var hovered = false
        @Environment(\.workspaceTheme) private var theme
        var body: some View {
            let state: SidebarNavAppearance.State = pressed ? .pressed : hovered ? .hovered : .rest
            SidebarNavButtonFace(title: style.title, symbol: style.symbol, emphasized: style.emphasized, badge: style.badge,
                                 appearance: SidebarNavAppearance(theme: theme, selected: style.selected, state: state))
                .onHover { hovered = $0 }
        }
    }
}

/// AppKit inserts space before a group row in a source list. Measure it once, even in a
/// workspace with no sections. Making the first discussion itself a group would indent it.
@MainActor private final class SourceListGroupSpacing: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let height: CGFloat = {
        let rows = SourceListGroupSpacing()
        let table = NSTableView()
        table.style = .sourceList
        table.dataSource = rows
        table.delegate = rows
        return withExtendedLifetime(rows) {
            table.rect(ofRow: 1).minY - table.rect(ofRow: 0).maxY
        }
    }()

    func numberOfRows(in tableView: NSTableView) -> Int { 2 }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { row == 1 }
}

/// The Inbox and Scheduled buttons observe their own counts.
struct SidebarNavGrid: View {
    let spec: SidebarNavSpec
    let inbox: InboxController
    let enterInbox: () -> Void
    let select: (Destination) -> Void

    var body: some View {
        SidebarNavGridLayout {
            ForEach(spec.items, id: \.self) { nav in button(nav).layoutValue(key: SidebarNavReservedWidth.self, value: nav.reservedWidth) }
        }
        .padding(.bottom, SourceListGroupSpacing.height)
    }

    @ViewBuilder private func button(_ nav: SidebarNav) -> some View {
        let selected = spec.selected == nav
        switch nav {
        case .inbox: InboxNavButton(inbox: inbox, enter: enterInbox)
        case .overview:
            SidebarNavButton(nav: nav, selected: selected) { select(.overview) }
                .sidebarCaptureID("dest:overview")
        case .newGoal:
            SidebarNavButton(nav: nav, selected: selected) { select(.newGoal) }
                .help(Shortcuts.help("New goal", .newGoal)).sidebarCaptureID("dest:newGoal")
        case .scheduled: ScheduledGoalsNavButton(selected: selected) { select(.scheduledGoals) }.sidebarCaptureID("dest:scheduledGoals")
        }
    }
}

extension SidebarNav {
    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .overview: "Overview"
        case .newGoal: "New goal"
        case .scheduled: "Scheduled goals"
        }
    }
    /// What the button says: its title, or a shorter one where the title would need a row of
    /// its own at the default width. Tooltips and VoiceOver keep the full title.
    var label: String { self == .scheduled ? "Scheduled" : title }
    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .overview: "square.grid.3x1.below.line.grid.1x2"
        case .newGoal: "square.and.pencil"
        case .scheduled: NavigationTarget.scheduledGoalsIcon
        }
    }

    /// Scheduled uses a semibold label when approvals are pending.
    var emphasizable: Bool { self == .scheduled }
    var showsCount: Bool { self == .inbox || self == .scheduled }

    var reservedWidth: CGFloat {
        let size = NSFont.systemFontSize
        let font = emphasizable ? NSFont.systemFont(ofSize: size, weight: .semibold) : NSFont.systemFont(ofSize: size)
        // SwiftUI lays text out at whole points, so these are rounded up as it rounds them.
        let badge = showsCount ? SidebarNavLayout.badgeGap + ceil(SidebarNavBadge.width(8)) : 0
        let text = ceil((label as NSString).size(withAttributes: [.font: font]).width)
        return SidebarNavLayout.leadingPadding + SidebarNavLayout.iconSize + SidebarNavLayout.iconGap + text + badge + SidebarNavLayout.trailingPadding
    }
}

/// Goes into Inbox mode (#376), with how many things need you on every host (`SidebarCounts`).
/// Inbox mode replaces the sidebar, so this button is never the current page.
struct InboxNavButton: View {
    @ObservedObject var inbox: InboxController
    let enter: () -> Void
    var body: some View {
        let count = RemoteHosts.shared.counts.inbox
        SidebarNavButton(nav: .inbox,
                         badge: count > 0 ? .count(count, .attention, help: nil) : nil, selected: false, action: enter)
            .help(Shortcuts.help("One thing at a time: what needs you, next to its goal", .inboxToggle))
            .accessibilityValue(count > 0 ? "\(count) waiting" : "")
            .accessibilityIdentifier("inbox-entry")
            .sidebarCaptureID("dest:inbox")
    }
}

/// Scheduled goals, with the number of script triggers waiting for the user's approval on
/// every host (`SidebarCounts`): it redraws when that number changes, not with the sidebar.
private struct ScheduledGoalsNavButton: View {
    let selected: Bool
    let action: () -> Void
    var body: some View {
        let pending = RemoteHosts.shared.counts.scheduled
        let countHelp = "\(pending) trigger\(pending == 1 ? "" : "s") waiting for your approval"
        SidebarNavButton(nav: .scheduled, emphasized: pending > 0,
                         badge: pending > 0 ? .count(pending, .unread, help: countHelp) : nil, selected: selected, action: action)
            .help("Scheduled goals: goals ymux creates at times you choose" + (pending > 0 ? ", and " + countHelp : ""))
            .accessibilityValue(pending > 0 ? "\(pending) waiting" : "")
    }
}
