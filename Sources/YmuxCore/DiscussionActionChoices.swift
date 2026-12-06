import YmuxProtocol

public enum DiscussionActionChoices {
    /// A click names the original posting and the exact options it displayed. Resolve
    /// it against current state in case the lead changed the request or asked again.
    public static func reply(goal: Goal, entries: [GoalLedgerEntry], entryID: String,
                             actionIndex: Int, selected: [String]) -> (action: String, text: String)? {
        guard let entry = entries.first(where: { $0.id == entryID }), entry.deletedAt == nil,
              entry.actions.indices.contains(actionIndex) else { return nil }
        let action = entry.actions[actionIndex]
        guard let choices = goal.choices(for: action), !selected.isEmpty,
              choices.allowsSeveral || selected.count == 1,
              entries.last(where: { $0.actions.contains(action) })?.id == entryID else { return nil }
        let indices = selected.compactMap { choices.options.firstIndex(of: $0) }
        guard indices.count == selected.count, let text = choices.reply(choosing: indices) else { return nil }
        return (action, text)
    }
}
