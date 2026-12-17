import Foundation
import YmuxProtocol

/// `ymux_update_goal`'s `action_choices` (#400): a request's fixed answers, by its index in the
/// call's `human_actions`. A choice that doesn't fit is dropped with a warning in the result and
/// never rejects the update (the lead's request is still saved, without buttons).
enum ActionChoiceRules {
    struct Parsed {
        /// The goal's choices after the call; nil when the call didn't name `action_choices`.
        var choices: [String: ActionChoices]?
        var dropped: [String] = []
    }

    /// `actions`: the call's `human_actions` as the goal saves them (index for index, empty for a
    /// line it drops), or the goal's current list when the call has none.
    static func parse(_ value: Any?, actions: [String]) -> Parsed {
        guard let value else { return Parsed(choices: nil) }
        guard let list = value as? [Any] else { return Parsed(choices: nil, dropped: ["action_choices must be an array of {action, options, multiple}; nothing changed"]) }
        var parsed = Parsed(choices: [:])
        for (n, element) in list.enumerated() {
            guard let entry = element as? [String: Any] else { parsed.dropped.append("entry \(n): not an object"); continue }
            guard let index = entry["action"] as? Int, actions.indices.contains(index), !actions[index].isEmpty else {
                parsed.dropped.append("entry \(n): action must be the index of a line in human_actions"); continue
            }
            let label = "action \(index)"
            guard let raw = entry["options"] as? [Any], raw.allSatisfy({ $0 is String }) else { parsed.dropped.append(label + ": options must be strings"); continue }
            let options = raw.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard ActionChoices.optionCount.contains(options.count) else { parsed.dropped.append(label + ": give 2–6 options"); continue }
            guard options.allSatisfy({ !$0.isEmpty && !$0.contains("\n") && $0.count <= ActionChoices.optionLength }) else {
                parsed.dropped.append(label + ": each option is one line of at most \(ActionChoices.optionLength) characters"); continue
            }
            guard Set(options).count == options.count else { parsed.dropped.append(label + ": options must differ"); continue }
            if let multiple = entry["multiple"], !(multiple is Bool) { parsed.dropped.append(label + ": multiple must be true or false"); continue }
            parsed.choices?[actions[index]] = ActionChoices(options: options, multiple: entry["multiple"] as? Bool == true ? true : nil)
        }
        return parsed
    }

    /// The goal's choices after an update: the call's, else the ones it had, for open requests only.
    static func apply(_ parsed: Parsed, to goal: inout Goal) {
        if let choices = parsed.choices { goal.humanActionChoices = choices }
        goal.pruneActionChoices()
    }

    /// The choices as `ymux_read_goal` and `ymux_update_goal` show them: by index in `human_actions`.
    static func info(_ goal: Goal) -> [Object] {
        goal.humanActions.enumerated().compactMap { index, action in
            guard let choices = goal.humanActionChoices?[action] else { return nil }
            var info: Object = ["action": index, "options": choices.options]
            if choices.allowsSeveral { info["multiple"] = true }
            return info
        }
    }
}

extension Goal {
    /// The fixed answers of an open request (#400).
    public func choices(for action: String) -> ActionChoices? {
        status != "done" && humanActions.contains(action) ? humanActionChoices?[action] : nil
    }
    /// Forgets the choices, and the denied calls (#477), of requests that aren't open any more.
    mutating func pruneActionChoices() {
        let kept = (humanActionChoices ?? [:]).filter { humanActions.contains($0.key) }
        humanActionChoices = kept.isEmpty ? nil : kept
        let links = (deniedCallLinks ?? [:]).filter { humanActions.contains($0.key) }
        deniedCallLinks = links.isEmpty ? nil : links
    }
}
