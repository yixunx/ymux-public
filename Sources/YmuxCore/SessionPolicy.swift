import Foundation

extension Coordinator {
    static func addContext(_ text: String, prefix: String, to context: inout Object) {
        let chars = Array(text)
        for start in stride(from: 0, to: chars.count, by: 2500) { context[String(format: "%@.%03d", prefix, start / 2500)] = ["kind": "application", "value": String(chars[start..<min(start + 2500, chars.count)])] }
    }
    /// Applies the session's model/effort overrides and any one-time handoff context
    /// to a Codex turn request. Stable role instructions travel via `developerInstructions`
    /// on `thread/start` and idle `thread/resume`, never as per-turn `ymux.session-policy.*`.
    static func withSessionPolicy(_ params: Object, session: Session) -> Object {
        var result = params
        if let choice = session.modelChoice { result["model"] = choice.model; if !choice.effort.isEmpty { result["effort"] = choice.effort } }
        if let handoff = session.handoffContext {
            var context = object(result["additionalContext"])
            context["ymux.handoff"] = ["kind": "application", "value": handoff]
            result["additionalContext"] = context
        }
        return result
    }
}
