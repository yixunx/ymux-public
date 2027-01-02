import Foundation
import YmuxPrompts
import YmuxProtocol

/// Details agents need only now and then, which their instructions point to instead of carrying
/// them (#394, #464). `ymux_guide` returns one topic; like `ymux_review_diff`'s writing guide, the
/// text is read when the work needs it. A new topic needs a new tool revision: a Codex thread
/// keeps the topic list it started with, so its instructions carry the text instead.
extension Coordinator {
    static let guideToolName = "ymux_guide"
    nonisolated static let inlineAppTopic = "inline_apps", pullRequestTopic = "pr_review", reviewCommentsTopic = "review_comments", backgroundTopic = "background_goals", routingTopic = "goal_routing"
    nonisolated static let guideTopics = [inlineAppTopic, pullRequestTopic, reviewCommentsTopic, backgroundTopic, routingTopic]
    private static let guideSubjects = [
        inlineAppTopic: "show the user an interactive app in a message: the ymux-app block, the window.ymux API, the sandbox and the limits",
        pullRequestTopic: "review someone else's pull request with a guided review: checking it out, findings and posting",
        reviewCommentsTopic: "answer the user's comments, replies and update requests on a guided review",
        backgroundTopic: "finish a run of a background goal, or bring the user in",
        routingTopic: "choose the project of a goal that has none, with the user's current routing instructions",
    ]
    /// The goal manager and goal leads get every topic; quick chat only posts inline apps.
    static func guideTools(_ topics: [String] = guideTopics) -> [Object] {
        [["name": guideToolName,
          "description": "Read a ymux guide your instructions point to, when the work needs it: " + topics.map { "\($0) (\(guideSubjects[$0] ?? ""))" }.joined(separator: "; ") + ". Read-only.",
          "inputSchema": ["type": "object", "properties": ["topic": ["type": "string", "enum": topics]], "required": ["topic"], "additionalProperties": false]]]
    }
    /// Whether the session's conversation has `ymux_guide`. Claude and pi register this build's
    /// tools whenever they connect; a Codex thread keeps the tools it started with.
    static func hasGuideTool(_ session: Session) -> Bool {
        session.provider != .codex || (session.reviewToolRevision ?? 0) >= guideToolRevision
    }
    /// Whether its `ymux_guide` has the topics for what applies only in some states of a goal (#464).
    static func hasGoalGuideTopics(_ session: Session) -> Bool {
        session.provider != .codex || (session.reviewToolRevision ?? 0) >= goalGuideToolRevision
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
    /// The conditions in the goal manager's and leads' prompts (prompts/README.md, "Conditions"): which
    /// tools and guides the conversation has. All are on but for a Codex thread from before them.
    static func promptToolConditions(_ session: Session) -> [String: PromptValue] {
        func since(_ revision: Int) -> PromptValue { .flag(session.provider != .codex || (session.reviewToolRevision ?? 0) >= revision) }
        return InlineAppFiles.guideValues.merging([
            "app_artifacts": since(appArtifactsToolRevision), "guide_tool": .flag(hasGuideTool(session)), "guide_topics": .flag(hasGoalGuideTopics(session)), "action_choices": .flag(hasActionChoices(session)),
            "triggers": .flag(hasTriggerTools(session)), "delete_reviews": .flag(hasDeleteReviewsTool(session)), "denied_calls": .flag(hasDeniedCalls(session)),
            "reopen_goal": .flag(hasReopenGoalTool(session)), "forward_message": .flag(hasForwardTool(session)),
            "app_action": session.isGoalManager && !session.isStandalone ? since(appActionToolRevision) : false,
            "schedule_tools": since(scheduledGoalToolRevision), "remote_host_tools": since(remoteHostToolRevision), "project_archive_tools": since(projectArchiveToolRevision),
            // Where the instructions carry the inline app guide itself, it's for a final answer.
            "answers_requests": false,
        ]) { $1 }
    }
    /// Where the session puts an app's block, in the inline app guide's words.
    static func inlineAppPlace(_ session: Session) -> String {
        if session.isQuickChat { return "your final answer" }
        if session.manager, session.coordinatorGoalID == nil { return "your final answer, or in ledger_message when you post in a goal's discussion," }
        return "ledger_message"
    }
    /// `routing`: the user's routing instructions, as they are now.
    static func guide(_ topic: String, for session: Session, routing: String = "") throws -> Object {
        switch topic {
        case inlineAppTopic: return ["topic": topic, "guide": InlineAppFiles.agentGuide(inlineAppPlace(session), artifacts: session.provider != .codex || (session.reviewToolRevision ?? 0) >= appArtifactsToolRevision)]
        case pullRequestTopic: return ["topic": topic, "guide": Prompt.pullRequestGuide.text()]
        case reviewCommentsTopic: return ["topic": topic, "guide": Prompt.reviewCommentsGuide.text()]
        case backgroundTopic: return ["topic": topic, "guide": Prompt.backgroundGoalsGuide.text()]
        case routingTopic: return ["topic": topic, "guide": Prompt.goalRoutingGuide.text(["routing_instructions": .text(routing)])]
        default: throw YmuxError.message("Unknown topic \(topic.debugDescription); use one of " + guideTopics.joined(separator: ", "))
        }
    }
}

/// Naming the topic where the work that needs it arrives (#464), and only while the conversation
/// doesn't have the guide: what it read is forgotten with the rest of what it has seen
/// (`forgetDeliveredContext`), on compaction, rollback or a new conversation.
@MainActor extension Coordinator {
    func noteGuideRead(_ topic: String, session: Session) {
        guard session.manager, !session.threadID.isEmpty, let i = state.sessions.firstIndex(where: { $0.id == session.id }) else { return }
        var read = state.sessions[i].readGuides.flatMap { $0.threadID == session.threadID ? $0 : nil } ?? ReadGuides(threadID: session.threadID, topics: [])
        guard !read.topics.contains(topic) else { return }
        read.topics.append(topic)
        state.sessions[i].readGuides = read
        saveUI()
    }
    /// One line for a prompt about `goals`, or nil when the reader has the guides it needs.
    /// `reviews`: the prompt brings guided-review feedback, or it waits in the inbox.
    func guideReminder(_ goals: [Goal], reader: String, reviews: Bool) -> String? {
        guard let session = state.sessions.first(where: { $0.id == reader }), session.manager, Self.hasGoalGuideTopics(session) else { return nil }
        let read = session.readGuides.flatMap { $0.threadID == session.threadID ? $0.topics : nil } ?? []
        let needed = [(Self.reviewCommentsTopic, "before you answer the review feedback", reviews),
                      (Self.routingTopic, "before you choose the goal's project", goals.contains { goalProjectIDs($0).isEmpty && $0.managerID == session.id && session.coordinatorGoalID == $0.id }),
                      (Self.backgroundTopic, "before you close the goal or ask the user for anything, because it runs in the background", goals.contains(where: goalRunsInBackground))]
            .filter { $0.2 && !read.contains($0.0) }.map { "topic \($0.0) \($0.1)" }
        return needed.isEmpty ? nil : "This conversation doesn't have the ymux_guide text it needs here. Read " + needed.joined(separator: ", and ") + "."
    }
    /// Whether an update needs `review_comments`: a comment, reply or update request. A request to
    /// proofread brings its own instructions.
    nonisolated static func needsReviewGuide(_ update: SupervisorUpdate) -> Bool { isInlineReview(update) && !update.detail.hasPrefix("<review_proofread") }
}
