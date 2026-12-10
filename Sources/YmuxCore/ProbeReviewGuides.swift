import Foundation

/// Guided reviews for probe fixtures (`ymux-probe --review-sidebar-fixture`, #309): written
/// through the lead's own tools, so they look like a real lead's. The app doesn't use it.
@MainActor public enum ProbeReviewGuides {
    /// Saves a guide of `worktree` from `base` to its HEAD for `lead`, one step per changed file;
    /// returns the guide's ID. `title` is the lead's name for the review (#320); `stepTitles`
    /// replace the steps' "Change <path>" titles in order.
    @discardableResult public static func save(_ c: Coordinator, lead: Session, goalID: String, worktree: String, base: String, summary: String,
                                               title: String? = nil, stepTitles: [String] = []) async throws -> String {
        let read = try await c.reviewTool("ymux_review_diff", manager: lead, args: ["goal_id": goalID, "worktree": worktree, "base": base])
        guard let map = read as? Object else { throw YmuxError.message("ymux_review_diff returned nothing") }
        let diff = try ReviewRepository.open(worktree).diff(base: string(map["base"]), head: string(map["head"]))
        let labels = Dictionary(uniqueKeysWithValues: diff.units.map { ($0.number, $0.label) })
        let steps: [Object] = diff.files.enumerated().map { index, file in
            ["title": stepTitles.indices.contains(index) ? stepTitles[index] : "Change " + file.path, "explanation": "What changed in `\(file.path)` and why.",
             "units": file.units.compactMap { labels[$0] }]
        }
        var args: Object = ["goal_id": goalID, "worktree": worktree, "base": string(map["base"]), "head": string(map["head"]), "summary": summary,
                            "least_certain": "The edge cases at the end of the diff.", "not_verified": "Nothing beyond the unit tests.", "steps": steps]
        if let title { args["title"] = title }
        let saved = try await c.reviewTool("ymux_save_review_guide", manager: lead, args: args)
        guard let id = (saved as? Object)?["guide_id"] as? String else { throw YmuxError.message("ymux_save_review_guide returned no guide") }
        return id
    }

    /// A guide with one version and a thread the lead answered, without a checkout behind it,
    /// for timing what lists guides (`--view-cost --review-guides`).
    public static func sample(goalID: String, worktree: String, branch: String, unseen: Date?) -> ReviewGuide {
        var guide = ReviewGuide(goalID: goalID, worktree: worktree)
        guide.versions = [ReviewGuideVersion(number: 1, base: "base", head: "head", branch: branch, summary: "s", leastCertain: "", notVerified: "", steps: [], authorID: "lead")]
        var comment = ReviewComment(version: 1, stepID: nil, anchor: nil, authorID: "human", body: "Why?")
        comment.replies = [ReviewReply(authorID: "lead", body: "Because.")]
        guide.comments = [comment]
        guide.unseenAt = unseen
        return guide
    }

    /// Runs the owner's delete tool from a fixture that has no live agent turn.
    public static func delete(_ c: Coordinator, lead: Session, goalID: String, guideIDs: [String]) async -> Object {
        await c.executeTool(id: UUID().uuidString, params: [
            "threadId": lead.threadID, "callId": UUID().uuidString, "tool": "ymux_delete_reviews",
            "arguments": ["goal_id": goalID, "guide_ids": guideIDs]
        ])
    }

    /// The lead's reply in a review thread, as `ymux_reply_review_comment` posts it.
    public static func reply(_ c: Coordinator, lead: Session, commentID: String, text: String) async throws {
        _ = try await c.reviewTool("ymux_reply_review_comment", manager: lead, args: ["comment_id": commentID, "text": text, "asks_user": false])
    }
}
