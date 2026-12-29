import SwiftUI
import YmuxCore
import YmuxProtocol

/// The fixed answers of a request. Sending an answer leaves the reply box alone.
struct ActionChoicesView: View {
    let choices: ActionChoices
    let answer: (String) -> Void
    /// Numbers on the buttons, for ⌘1 and then 1–9 in Inbox mode.
    var digits = false
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.inboxBackdrop) private var backdrop
    @State private var picked: Set<Int> = []

    var body: some View {
        ChoiceFlow(spacing: 6) {
            ForEach(Array(choices.options.enumerated()), id: \.offset) { index, option in
                Button { tap(index, option: option) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if choices.allowsSeveral {
                            Image(systemName: picked.contains(index) ? "checkmark.square.fill" : "square").font(.system(size: 11))
                        }
                        if digits, index < 9 {
                            Text("\(index + 1)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(ink(.secondaryText)).accessibilityHidden(true)
                        }
                        Text(LedgerMarkdown.attributedInline(option)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .buttonStyle(ChoiceButtonStyle(selected: picked.contains(index)))
                .help(choices.allowsSeveral ? "Choose it; Send replies with what you chose" : "Reply with this answer")
                .accessibilityLabel(LedgerMarkdown.plainInline(option))
                .accessibilityAddTraits(picked.contains(index) ? .isSelected : [])
                .accessibilityIdentifier("action-choice")
            }
            if choices.allowsSeveral {
                Button("Send \(picked.count)") {
                    guard let reply = choices.reply(choosing: Array(picked)) else { return }
                    answer(reply)
                    picked.removeAll()
                }
                .buttonStyle(ChoiceButtonStyle(selected: true, prominent: true))
                .disabled(picked.isEmpty).accessibilityIdentifier("action-choice-send")
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("action-choices")
    }

    private func tap(_ index: Int, option: String) {
        if choices.allowsSeveral {
            if picked.remove(index) == nil { picked.insert(index) }
        } else {
            answer(option)
        }
    }

    private func ink(_ role: WorkspaceTheme.Role) -> Color {
        backdrop.map { theme.inboxInk(role, over: $0) } ?? theme.color(role)
    }
}

/// One answer: a rounded button that wraps a long answer, filled when chosen.
struct ChoiceButtonStyle: ButtonStyle {
    var selected = false
    var prominent = false
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let fill = selected ? theme.accentColor.opacity(prominent ? 0.9 : 0.22) : theme.textColor.opacity(configuration.isPressed ? 0.14 : hovering ? 0.09 : 0.05)
        configuration.label
            .font(.callout)
            .foregroundStyle(prominent && selected ? Color(nsColor: NSColor(themeHex: WorkspaceTheme.label(on: theme.accent))) : theme.textColor)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(selected ? theme.accentColor : theme.borderColor, lineWidth: 1))
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovering = $0 }
    }
}

/// Lays its views out in rows, as text wraps: as many on a row as fit, then the next row.
struct ChoiceFlow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing; row = max(row, size.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, height: CGFloat = 0
        var row: [(view: LayoutSubview, x: CGFloat, size: CGSize)] = []
        // Centered in their row: a prominent button is taller than a plain one.
        func place() {
            for item in row { item.view.place(at: CGPoint(x: item.x, y: y + (height - item.size.height) / 2), proposal: ProposedViewSize(item.size)) }
        }
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + size.width > bounds.maxX { place(); x = bounds.minX; y += height + spacing; height = 0; row = [] }
            row.append((view, x, size))
            x += size.width + spacing; height = max(height, size.height)
        }
        place()
    }
}
