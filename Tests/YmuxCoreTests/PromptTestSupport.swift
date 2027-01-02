import Foundation
@testable import YmuxCore
import YmuxPrompts

/// The prompts (`prompts/`) as tests about their wording read them, with every condition on
/// unless a test turns it off.
extension Coordinator {
    private static func rendered(_ prompt: Prompt, _ off: [String: Bool] = [:]) -> String {
        let names = ["app_artifacts", "guide_tool", "guide_topics", "action_choices", "triggers", "delete_reviews", "denied_calls", "reopen_goal", "forward_message", "schedule_tools", "remote_host_tools", "project_archive_tools"]
        var values: [String: PromptValue] = InlineAppFiles.guideValues.merging(["answers_requests": false, "session_id": "S1", "goal_id": "G1", "generation": "1", "routing_instructions": ""]) { $1 }
        values["app_action"] = .flag(prompt == .goalManager)
        for name in names { values[name] = .flag(off[name] ?? true) }
        return prompt.text(values)
    }
    static var managerInstructions: String { rendered(.goalManager) }
    static func managerInstructions(topics: Bool, guide: Bool) -> String { rendered(.goalManager, ["guide_topics": topics, "guide_tool": guide]) }
    static var goalOwnerInstructions: String { rendered(.goalLead) }
    static func goalOwnerInstructions(topics: Bool, guide: Bool, choices: Bool, triggers: Bool = true) -> String {
        rendered(.goalLead, ["guide_topics": topics, "guide_tool": guide, "action_choices": choices, "triggers": triggers])
    }
    static var goalCompletionInstructions: String { rendered(.goalCompletion) }
    /// The lead's paragraph about side goals.
    static var sideGoalInstructions: String { goalOwnerInstructions.components(separatedBy: "\n\n").first { $0.hasPrefix("Lead: call ymux_update_goal without goal_id") } ?? "" }
    static var goalLinkInstruction: String { Prompt.goalLink.text() }
    static var reviewCommentsGuide: String { Prompt.reviewCommentsGuide.text() }
    static var backgroundGoalGuide: String { Prompt.backgroundGoalsGuide.text() }
    static var ownerRouting: String { Prompt.routingRules.text() }
    static var quickChatInstructions: String { quickChatInstructions(guide: true) }
}
extension InlineAppFiles {
    /// How the inline app guide starts its part about requests (#484).
    static let requestGuide = "When a request in human_actions asks the user to answer in the app, add \"action\" to the block"
}
