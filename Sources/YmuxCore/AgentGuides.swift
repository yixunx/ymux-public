import Foundation
import YmuxProtocol

/// Details agents need only now and then, which their instructions point to instead of carrying
/// on every turn (#394). `ymux_guide` returns one topic; like `ymux_review_diff`'s writing guide,
/// the text is read when the work needs it. One tool for every topic, so a new topic needs no
/// new tool and no new tool revision for Codex threads.
extension Coordinator {
    static let guideToolName = "ymux_guide"
    static let guideTopics = ["inline_apps", "pr_review"]
    /// The goal manager, goal leads and quick chat: the roles that can post an inline app.
    static var guideTools: [Object] {
        [["name": guideToolName,
          "description": "Read a ymux guide your instructions point to, when the work needs it: inline_apps (show the user an interactive app in a message: the ymux-app block, the window.ymux API, the sandbox and the limits) or pr_review (review someone else's pull request with a guided review: checking it out, findings and posting). Read-only.",
          "inputSchema": ["type": "object", "properties": ["topic": ["type": "string", "enum": guideTopics]], "required": ["topic"], "additionalProperties": false]]]
    }
    /// Whether the session's conversation has `ymux_guide`. Claude and pi register this build's
    /// tools whenever they connect; a Codex thread keeps the tools it started with.
    static func hasGuideTool(_ session: Session) -> Bool {
        session.provider != .codex || (session.reviewToolRevision ?? 0) >= guideToolRevision
    }
    /// Whether the session's `ymux_update_goal` has `action_choices` (#400); as with the guide, a
    /// Codex thread keeps the tools it started with.
    static func hasActionChoices(_ session: Session) -> Bool {
        session.provider != .codex || (session.reviewToolRevision ?? 0) >= actionChoicesToolRevision
    }
    /// Whether the session has `ymux_list_triggers` and `ymux_propose_trigger`.
    static func hasTriggerTools(_ session: Session) -> Bool {
        session.provider != .codex || (session.reviewToolRevision ?? 0) >= triggerToolRevision
    }
    /// The one sentence a lead's instructions have about a request's fixed answers (#400); the
    /// parameter's description has the rest.
    static let actionChoicesPointer = "Use action_choices for a request with a few fixed answers (A/B/C, yes/no) so the user can send a reply immediately, with one tap or with Send when several answers belong together."
    /// What the instructions keep about inline apps: when one fits, and where the details are.
    static func inlineAppPointer(_ place: String) -> String {
        "When the user must decide many items one by one (keep or archive, which findings to fix, approve a list, tune parameters), you can show a small interactive app in \(place) instead of asking for a typed list. Before writing one, read ymux_guide with topic inline_apps: it has the ymux-app block, the window.ymux API and the limits."
    }
    /// Where the session puts an app's block, in the inline app guide's words.
    static func inlineAppPlace(_ session: Session) -> String {
        if session.isQuickChat { return "your final answer" }
        if session.manager, session.coordinatorGoalID == nil { return "your final answer, or in ledger_message when you post in a goal's discussion," }
        return "ledger_message"
    }
    static func guide(_ topic: String, for session: Session) throws -> Object {
        switch topic {
        case "inline_apps": return ["topic": topic, "guide": InlineAppFiles.agentGuide(inlineAppPlace(session))]
        case "pr_review": return ["topic": topic, "guide": pullRequestReviewGuide]
        default: throw YmuxError.message("Unknown topic \(topic.debugDescription); use one of " + guideTopics.joined(separator: ", "))
        }
    }
}
