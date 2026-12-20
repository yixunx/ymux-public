import AppKit
import SwiftUI
import YmuxCore

/// Where the sidebar's top buttons go (#489), row by row: two neighbouring buttons share a row
/// when both fit half of it, and a button too wide for half a row takes the whole row. The
/// widths a button is measured at leave room for its bold title and an unread dot or a
/// one-digit count (`reservedWidth`), so a mark coming and going never moves the buttons (a
/// longer count shortens the title instead), and the rows depend only on the sidebar's width: dragging its edge moves through the same arrangements at the
/// same widths each way and can't flicker. A wider sidebar never takes more rows.
enum SidebarNavLayout {
    /// Between the two buttons of a row.
    static let spacing: CGFloat = 4
    /// Every button's height, in a shared row or alone.
    static let buttonHeight: CGFloat = 26
    /// Between rows of buttons.
    static let rowSpacing: CGFloat = 4
    /// The grid's edges line up with the selected row's highlight (`SidebarRowView`).
    static let horizontalInset: CGFloat = 10
    /// Space above the grid and between it and the first section. With six rows the grid is
    /// as tall as the six plain 30pt rows it replaces.
    static let topPadding: CGFloat = 0, bottomPadding: CGFloat = 4

    /// A button's face, left to right: padding, icon, gap, title, at least `badgeGap`, badge,
    /// padding. The trailing padding is the smaller one, so a count sits close to the edge.
    /// Tight enough that from 278 pt, just under the default width, every button fits half a
    /// row, Goal manager's bold title with its unread dot or count too.
    static let leadingPadding: CGFloat = 5, trailingPadding: CGFloat = 4
    static let iconSize: CGFloat = 16, iconGap: CGFloat = 4, badgeGap: CGFloat = 3
    /// The tallest a symbol is drawn, about its height at the text's size.
    static let iconHeight: CGFloat = 13
    static let dotSize: CGFloat = 6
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

/// The width a button keeps for itself in the grid (`SidebarNav.reservedWidth`): the grid
/// measures a button at its own width or this, whichever is larger.
struct SidebarNavReservedWidth: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

/// The grid as a SwiftUI layout: it asks each button for its natural width.
struct SidebarNavGridLayout: Layout {
    static func natural(_ subviews: Subviews) -> [CGFloat] {
        subviews.map { max($0.sizeThatFits(.unspecified).width, $0[SidebarNavReservedWidth.self]) }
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

/// What a button shows on its right: a count, or a dot for an unread answer.
enum SidebarNavBadge: Equatable {
    case count(Int, WorkspaceTheme.Role, help: String?)
    case dot(WorkspaceTheme.Role, help: String)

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
    var running = false
    var emphasized = false
    var badge: SidebarNavBadge?
    let appearance: SidebarNavAppearance
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SidebarNavLayout.cornerRadius, style: .continuous)
        HStack(spacing: 0) {
            Color.clear.frame(width: SidebarNavLayout.iconSize, height: SidebarNavLayout.iconSize).overlay(
                // Scaled into the box, so wide symbols (Quick chat's, Scheduled's) stay inside it.
                Image(systemName: symbol).resizable().scaledToFit()
                    .frame(width: SidebarNavLayout.iconSize, height: SidebarNavLayout.iconHeight)
                    .foregroundStyle(running ? theme.workingColor : theme.secondaryTextColor)
                    .overlay(alignment: .topTrailing) {
                        if running { Image(systemName: "play.fill").font(.system(size: 6, weight: .bold)).foregroundStyle(theme.workingColor).offset(x: 4, y: -3) }
                    })
                .padding(.trailing, SidebarNavLayout.iconGap)
            Text(title).fontWeight(emphasized ? .semibold : nil).foregroundStyle(theme.textColor)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: badge == nil ? 0 : SidebarNavLayout.badgeGap)
            switch badge {
            case .count(let count, let role, let help):
                Text(SidebarNavBadge.label(count)).font(SidebarNavBadge.font).foregroundStyle(theme.color(role))
                    .fixedSize().help(help ?? "")
            case .dot(let role, let help):
                Circle().fill(theme.color(role)).frame(width: SidebarNavLayout.dotSize, height: SidebarNavLayout.dotSize)
                    .frame(height: 14).help(help)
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
    var running = false
    var emphasized = false
    var badge: SidebarNavBadge?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Style(title: nav.label, symbol: nav.symbol, running: running, emphasized: emphasized, badge: badge, selected: selected))
            .accessibilityLabel(nav.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private struct Style: ButtonStyle {
        let title: String, symbol: String, running: Bool, emphasized: Bool, badge: SidebarNavBadge?, selected: Bool
        func makeBody(configuration: Configuration) -> some View { Face(style: self, pressed: configuration.isPressed) }
    }

    private struct Face: View {
        let style: Style
        let pressed: Bool
        @State private var hovered = false
        @Environment(\.workspaceTheme) private var theme
        var body: some View {
            let state: SidebarNavAppearance.State = pressed ? .pressed : hovered ? .hovered : .rest
            SidebarNavButtonFace(title: style.title, symbol: style.symbol, running: style.running, emphasized: style.emphasized, badge: style.badge,
                                 appearance: SidebarNavAppearance(theme: theme, selected: style.selected, state: state))
                .onHover { hovered = $0 }
        }
    }
}

/// The sidebar's top buttons in their grid (#489). Each button observes what it shows (the
/// goal manager's and Quick chat's marks, the counts in `SidebarCounts`), so a count's change
/// redraws that button only.
struct SidebarNavGrid: View {
    let spec: SidebarNavSpec
    let model: any WorkspaceHost
    let inbox: InboxController
    let enterInbox: () -> Void
    let select: (Destination) -> Void

    var body: some View {
        SidebarNavGridLayout {
            ForEach(spec.items, id: \.self) { nav in button(nav).layoutValue(key: SidebarNavReservedWidth.self, value: nav.reservedWidth) }
        }
        .padding(.top, SidebarNavLayout.topPadding).padding(.bottom, SidebarNavLayout.bottomPadding)
    }

    @ViewBuilder private func button(_ nav: SidebarNav) -> some View {
        let selected = spec.selected == nav
        switch nav {
        case .inbox: InboxNavButton(inbox: inbox, enter: enterInbox)
        case .overview:
            SidebarNavButton(nav: nav, selected: selected) { select(.overview) }
                .sidebarCaptureID("dest:overview")
        case .manager: ManagerNavButton(model: model, selected: selected) { select(.manager) }.sidebarCaptureID("dest:manager")
        case .newGoal:
            SidebarNavButton(nav: nav, selected: selected) { select(.newGoal) }
                .help("New goal (⌘N)").sidebarCaptureID("dest:newGoal")
        case .quickChat: QuickChatNavButton(model: model, selected: selected) { select(.quickChat) }.sidebarCaptureID("dest:quickChat")
        case .scheduled: ScheduledGoalsNavButton(selected: selected) { select(.scheduledGoals) }.sidebarCaptureID("dest:scheduledGoals")
        }
    }
}

extension SidebarNav {
    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .overview: "Overview"
        case .manager: "Goal manager"
        case .newGoal: "New goal"
        case .quickChat: "Quick chat"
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
        case .manager: "sparkles"
        case .newGoal: "square.and.pencil"
        case .quickChat: "bubble.left.and.text.bubble.right"
        case .scheduled: NavigationTarget.scheduledGoalsIcon
        }
    }

    /// What a button can show besides its title: a count (and then a semibold title), or an
    /// unread dot (with a semibold title).
    enum Marks { case none, count, emphasizedCount, emphasizedDot }
    var marks: Marks {
        switch self {
        case .inbox: .count
        case .overview, .newGoal: .none
        case .manager, .scheduled: .emphasizedCount
        case .quickChat: .emphasizedDot
        }
    }

    var emphasizable: Bool { marks == .emphasizedCount || marks == .emphasizedDot }

    /// The width this button keeps in the grid whatever it shows: its label in the weight its
    /// marks can give it, and room for an unread dot or a one-digit count, whichever is wider.
    /// The rows never change with a mark; a count of 10 or more shortens the title if the
    /// button has no room for it.
    var reservedWidth: CGFloat {
        let size = NSFont.systemFontSize
        let font = emphasizable ? NSFont.systemFont(ofSize: size, weight: .semibold) : NSFont.systemFont(ofSize: size)
        // SwiftUI lays text out at whole points, so these are rounded up as it rounds them.
        let mark = SidebarNavLayout.badgeGap + max(SidebarNavLayout.dotSize, ceil(SidebarNavBadge.width(8)))
        let badge: CGFloat = marks == .none ? 0 : mark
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
            .help("One thing at a time: what needs you, next to its goal (⇧⌘I)")
            .accessibilityValue(count > 0 ? "\(count) waiting" : "")
            .accessibilityIdentifier("inbox-entry")
            .sidebarCaptureID("dest:inbox")
    }
}

/// The goal manager (#280), marked as a goal's row is (`NextGoalRow`): the icon in the working
/// color with a play mark while it works, an unread dot and a semibold title when it answered
/// since you looked, and the count of messages waiting in its inbox.
private struct ManagerNavButton: View {
    let model: any WorkspaceHost
    let selected: Bool
    let action: () -> Void
    var body: some View {
        let projection = model.projection
        DiscussionNavButton(nav: .manager, running: projection.managerRunning, unseen: projection.managerUnseen, count: projection.managerInboxCount,
                            countHelp: nil, selected: selected, action: action)
    }
}

/// Quick chat (#303), marked as the goal manager is.
private struct QuickChatNavButton: View {
    let model: any WorkspaceHost
    let selected: Bool
    let action: () -> Void
    var body: some View {
        DiscussionNavButton(nav: .quickChat, running: model.projection.quickChatRunning, unseen: model.projection.quickChatUnseen,
                            selected: selected, action: action)
            .help("A goal-free agent for quick questions")
    }
}

/// Scheduled goals, with the number of script triggers waiting for the user's approval on
/// every host (`SidebarCounts`): it redraws when that number changes, not with the sidebar.
private struct ScheduledGoalsNavButton: View {
    let selected: Bool
    let action: () -> Void
    var body: some View {
        let pending = RemoteHosts.shared.counts.scheduled
        DiscussionNavButton(nav: .scheduled, running: false, unseen: false, count: pending,
                            countHelp: "\(pending) trigger\(pending == 1 ? "" : "s") waiting for your approval", selected: selected, action: action)
            .help(pending > 0 ? "Scheduled goals: goals ymux creates at times you choose, and \(pending) trigger\(pending == 1 ? "" : "s") waiting for your approval" : "Scheduled goals: goals ymux creates at times you choose")
    }
}

private struct DiscussionNavButton: View {
    let nav: SidebarNav
    let running: Bool
    let unseen: Bool
    var count = 0
    /// The count's tooltip; the goal manager's inbox by default.
    var countHelp: String?
    let selected: Bool
    let action: () -> Void
    var body: some View {
        let badge: SidebarNavBadge? = count > 0
            ? .count(count, .unread, help: countHelp ?? "\(count) messages waiting for the goal manager. Talk to it to have it read them.")
            : unseen ? .dot(.unread, help: nav.title + " answered since you last looked") : nil
        SidebarNavButton(nav: nav, running: running, emphasized: unseen || count > 0, badge: badge, selected: selected, action: action)
            .help(running ? nav.title + " is working" : "")
            .accessibilityValue((count > 0 ? "\(count) waiting, " : "") + (unseen ? "Unread, " : "") + (running ? "Working" : ""))
    }
}
