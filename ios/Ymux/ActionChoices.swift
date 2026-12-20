import SwiftUI
import YmuxProtocol

extension AppModel {
    /// The fixed answers of an open request.
    func choices(_ goal: HostAPI.GoalSummary, _ action: String) -> ActionChoices? {
        goal.status == "done" || !goal.humanActions.contains(action) ? nil : goal.actionChoices?[action]
    }
}

/// A request's fixed answers on the goal page, in the discussion and in Needs you.
struct ChoiceButtons: View {
    let model: AppModel
    let goalID: String
    let action: String
    let choices: ActionChoices
    /// Smaller, for a row of the Needs you list.
    var compact = false
    /// The discussion keeps the asking post loaded when the reply arrives at a page boundary.
    var onSend: ((String) -> Void)? = nil

    @State private var picked: Set<Int> = []

    var body: some View {
        ChoiceFlow(spacing: 8) {
            ForEach(Array(choices.options.enumerated()), id: \.offset) { index, option in
                let on = picked.contains(index)
                Button {
                    if choices.allowsSeveral { if picked.remove(index) == nil { picked.insert(index) } }
                    else { send(option) }
                } label: {
                    HStack(spacing: 6) {
                        if choices.allowsSeveral { Image(systemName: on ? "checkmark.square.fill" : "square") }
                        Text(MarkdownText.attributed(option)).multilineTextAlignment(.leading)
                    }
                    .font(compact ? .subheadline : .body)
                    .padding(.horizontal, compact ? 11 : 14).padding(.vertical, compact ? 6 : 8)
                    .frame(minHeight: 36)
                    .foregroundStyle(on ? Color.white : Color.accentColor)
                    .background(Capsule().fill(on ? Color.accentColor : Color.accentColor.opacity(0.1)))
                    .overlay(Capsule().strokeBorder(Color.accentColor.opacity(on ? 0 : 0.55)))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(MarkdownText.attributed(option).characters))
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityIdentifier(onSend == nil ? "choice" : "discussion-choice")
            }
            if choices.allowsSeveral {
                Button("Send \(picked.count)") {
                    guard let reply = choices.reply(choosing: Array(picked)) else { return }
                    send(reply)
                    picked.removeAll()
                }
                .buttonStyle(.borderedProminent).disabled(picked.isEmpty).accessibilityIdentifier(onSend == nil ? "choice-send" : "discussion-choice-send")
            }
        }
        .disabled(model.isSendingActionReply(goalID, action: action))
        .accessibilityElement(children: .contain)
    }

    private func send(_ text: String) {
        Task { await model.answerHumanAction(goalID, action: action, text: text, onSend: onSend) }
    }
}

/// Lays its views out in rows, as text wraps.
struct ChoiceFlow: Layout {
    var spacing: CGFloat = 8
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
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; row = max(row, size.height)
        }
    }
}
