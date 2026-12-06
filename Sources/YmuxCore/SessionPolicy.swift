import Foundation

extension Coordinator {
    static func addContext(_ text: String, prefix: String, to context: inout Object) {
        let chars = Array(text)
        for start in stride(from: 0, to: chars.count, by: 2500) { context[String(format: "%@.%03d", prefix, start / 2500)] = ["kind": "application", "value": String(chars[start..<min(start + 2500, chars.count)])] }
    }
    /// Resume can retain old thread instructions. Codex also clips large
    /// individual context entries, so deliver complete current policy in bounded
    /// parts instead of silently losing the middle of a long manager policy.
    /// A thread that already holds the current policy skips it (see `turnParameters`).
    static func withSessionPolicy(_ params: Object, session: Session, includePolicy: Bool = true, routing: String = "", conditions: InstructionConditions = .all) -> Object {
        var result = params
        if let choice = session.modelChoice { result["model"] = choice.model; if !choice.effort.isEmpty { result["effort"] = choice.effort } }
        if let handoff = session.handoffContext {
            var context = object(result["additionalContext"])
            context["ymux.handoff"] = ["kind": "application", "value": handoff]
            result["additionalContext"] = context
        }
        guard !session.isStandalone, includePolicy else { return result }
        var context = object(result["additionalContext"])
        let characters = Array(instructions(for: session, routing: routing, conditions: conditions))
        let size = 2500
        let count = (characters.count + size - 1) / size
        for part in 0..<count {
            let start = part * size
            let value = String(characters[start..<min(start + size, characters.count)])
            context[String(format: "ymux.session-policy.%02d", part)] = ["kind": "application", "value": value]
        }
        result["additionalContext"] = context
        return result
    }
}
