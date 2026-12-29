import SwiftUI
import YmuxCore

/// A goal with several requests (#399). Each request has its own card, and only the chosen one
/// is open (#411). Handled requests share a disclosure below the cards (#407).
struct InboxGoalCard<Content: View, Outcome: View>: View {
    @ObservedObject var inbox: InboxController
    let item: InboxItem
    let rows: [InboxSession.Row]
    let reply: (InboxItem) -> Void
    /// The chosen request's content, as the one-request card shows it.
    let content: (InboxItem, Bool) -> Content
    let outcome: (InboxSession.Outcome, String) -> Outcome
    let openReview: (String) -> Void
    let showDiscussion: () -> Void
    /// The review of the open request the keyboard is on, for its list to outline.
    @Binding var reviewOutline: String?
    @Environment(\.workspaceTheme) private var theme
    @State private var focused = false
    @State private var cursor: KeyStop?
    @State private var showsDone = false

    private static var discussion: String { "discussion" }
    var body: some View {
        let sidebar: String = theme.color(.sidebar)
        let numberedRows = Array(rows.enumerated())
        let mainRows = numberedRows.filter { !folds($0.element) }
        let doneRows = numberedRows.filter { folds($0.element) }
        let visibleRows = showsDone ? mainRows + doneRows : mainRows
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(mainRows, id: \.element.id) { index, row in
                    let surface = InboxRequestSurface(theme: theme, focused: focused && cursor == .request(row.id))
                    if row.id == item.id {
                        open(row, number: index + 1, background: surface.backdrop).modifier(surface)
                    } else {
                        collapsed(row, number: index + 1, background: surface.backdrop).modifier(surface)
                    }
                }
                if !doneRows.isEmpty { doneDisclosure(count: doneRows.count, background: sidebar) }
                if showsDone {
                    ForEach(doneRows, id: \.element.id) { index, row in
                        collapsed(row, number: index + 1, background: sidebar, outline: focused && cursor == .request(row.id))
                    }
                }
            }
            .background { keys(visibleRows: visibleRows.map(\.element)) }
            .accessibilityElement(children: .contain).accessibilityLabel("Requests of this goal").accessibilityIdentifier("inbox-goal-rows")
            InboxGoalControls(inbox: inbox, item: item, grouped: true)
        }
    }

    // MARK: Rows

    private func folds(_ row: InboxSession.Row) -> Bool {
        guard row.id != item.id else { return false }
        switch row.state {
        case .open, .waitsForLead, .over(.parked): return false
        case .pending, .over: return true
        }
    }

    private func doneDisclosure(count: Int, background: String) -> some View {
        Button { showsDone.toggle() } label: {
            HStack(spacing: 7) {
                Image(systemName: "checkmark").font(.system(size: 13)).frame(width: 16)
                    .foregroundStyle(theme.successColor).accessibilityHidden(true)
                Text("\(count) done").font(.callout)
                Spacer(minLength: 0)
                Image(systemName: showsDone ? "chevron.up" : "chevron.down").font(.caption).accessibilityHidden(true)
            }
            .foregroundStyle(theme.inboxInk(.secondaryText, over: background))
        }
        .buttonStyle(InboxReviewRowStyle(on: false, focused: false))
        .accessibilityValue(showsDone ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("inbox-goal-done")
    }

    /// The chosen request: its whole content, what became of it, or what handles it.
    private func open(_ row: InboxSession.Row, number: Int, background: String) -> some View {
        let session = inbox.session, over = session?.currentOutcome
        let hint = over == nil ? InboxLabels.approveHint(item, session) : nil
        let handling = InboxHandling(inbox: inbox, item: item, reply: reply)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                mark(row, number: number, background: background)
                VStack(alignment: .leading, spacing: 6) {
                    if let kind = kindName(row.item) { Text(kind).font(.caption.weight(.semibold)).textCase(.uppercase).foregroundStyle(theme.inboxInk(.secondaryText, over: background)) }
                    content(row.item, over != nil)
                }
            }
            if let hint { Text(hint).font(.caption).foregroundStyle(theme.inboxInk(.secondaryText, over: background)).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("inbox-approve-hint") }
            if let over { outcome(over, background) }
            else if !handling.isEmpty, !inbox.isAway { handling.padding(.top, 2) }
        }
        .padding(10)
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isSelected).accessibilityIdentifier("inbox-goal-row-open")
    }
    /// A one-line preview; a click chooses the request.
    private func collapsed(_ row: InboxSession.Row, number: Int, background: String, outline: Bool = false) -> some View {
        let over: Bool = { if case .over = row.state { return true }; return row.state == .pending }()
        let ink = theme.inboxInk(.secondaryText, over: background)
        return Button { inbox.choose(row.item) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                mark(row, number: number, background: background)
                Text((kindName(row.item).map { $0 + ": " } ?? "") + inbox.title(row.item))
                    .font(.callout).lineLimit(1).strikethrough(over, color: ink)
                if let state = stateText(row) {
                    Text(state).font(.caption).lineLimit(1).layoutPriority(1)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(ink)
        }
        .buttonStyle(InboxReviewRowStyle(on: false, focused: outline))
        .help("Choose it: the page goes to it")
        .accessibilityLabel(inbox.title(row.item) + (stateText(row).map { ", " + $0 } ?? "")).accessibilityIdentifier("inbox-goal-row")
    }
    /// The number, or what became of it.
    private func mark(_ row: InboxSession.Row, number: Int, background: String) -> some View {
        Group {
            switch row.state {
            case .over(let outcome) where outcome == .closed || outcome == .snoozed:
                Image(systemName: "minus.circle").foregroundStyle(theme.inboxInk(.secondaryText, over: background))
            case .over, .pending: Image(systemName: row.state == .pending ? "checkmark.circle" : "checkmark.circle.fill").foregroundStyle(theme.successColor)
            case .waitsForLead: Image(systemName: "ellipsis.circle").foregroundStyle(theme.inboxInk(.secondaryText, over: background))
            case .open: Image(systemName: "\(min(number, 50)).circle").foregroundStyle(theme.inboxInk(.attention, over: background))
            }
        }
        .font(.system(size: 13)).frame(width: 16)
        .accessibilityHidden(true)
    }
    private func stateText(_ row: InboxSession.Row) -> String? {
        switch row.state {
        case .open: return nil
        case .waitsForLead: return "Waiting for the lead"
        case .pending: return "Done (Undo above)"
        case .over(let outcome): return outcome.label
        }
    }
    /// What it is, when it isn't a plain request.
    private func kindName(_ item: InboxItem) -> String? {
        switch item.kind {
        // An agent's request has it in its title.
        case .action, .attention: return nil
        case .localTask: return "Local task"
        case .review, .reviews: return "Review"
        case .problem: return "Problem"
        }
    }

    // MARK: Keyboard

    private enum KeyStop: Equatable {
        case request(String), review(String)
    }

    /// Visible requests, plus the chosen request's discussion and reviews if it links several.
    private func keys(visibleRows: [InboxSession.Row]) -> some View {
        let selected = KeyStop.request(item.id)
        let stops = visibleRows.flatMap { row -> [KeyStop] in
            let request = KeyStop.request(row.id)
            guard request == selected, item.hasSeveralReviews else { return [request] }
            return [request, .review(Self.discussion)] + item.requestGuides.map(KeyStop.review)
        }
        return InboxListKeys(request: inbox.rowsFocusRequest, focused: { on in
            focused = on
            if on { cursor = selected } else { reviewOutline = nil }
        }, move: { step in
            guard let index = cursor.flatMap(stops.firstIndex(of:)) ?? stops.firstIndex(of: selected) else { return }
            cursor = stops[min(max(index + step, 0), stops.count - 1)]
            if case .review(let id) = cursor { reviewOutline = id } else { reviewOutline = nil }
        }, open: {
            guard let cursor, stops.contains(cursor) else { return }
            switch cursor {
            case .request(let id):
                if let row = visibleRows.first(where: { $0.id == id }) { inbox.choose(row.item) }
            case .review(let id):
                if id == Self.discussion { showDiscussion() } else { openReview(id) }
            }
        }, digit: { inbox.answer(number: $0) })
    }
}

/// In the bar (⌃⌘S): the goal's requests, how many are handled, and a way to choose one (#399).
struct InboxRowsMenu: View {
    @ObservedObject var inbox: InboxController
    var body: some View {
        let rows = inbox.rows, current = inbox.current?.id
        let done = inbox.session?.groupProgress?.done ?? 0
        Menu {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                Toggle(isOn: Binding(get: { row.id == current }, set: { _ in inbox.choose(row.item) })) {
                    Text("\(index + 1). " + inbox.title(row.item) + label(row.state))
                }
            }
        } label: {
            InboxButtonLabel(title: "\(done) of \(rows.count) done", symbol: "square.stack", trailingSymbol: "chevron.down")
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(InboxButtonStyle(compact: true))
        .help("This goal's requests").accessibilityIdentifier("inbox-rows-menu")
    }
    private func label(_ state: InboxSession.RowState) -> String {
        switch state {
        case .open: return ""
        case .waitsForLead: return " (waiting for the lead)"
        case .pending: return " (done)"
        case .over(let outcome): return " (" + outcome.label.lowercased() + ")"
        }
    }
}
