import Foundation
import CoreFoundation

@MainActor extension Coordinator {
    static func hasDeleteReviewsTool(_ session: Session) -> Bool {
        session.provider != .codex || (session.reviewToolRevision ?? 0) >= deleteReviewsToolRevision
    }

    func deleteReviews(manager: Session, args: Object) throws -> Object {
        let goal = try ownedGoal(string(args["goal_id"]), managerID: manager.id)
        try ensureGoalNotMoving(goal.id)
        guard let ids = args["guide_ids"] as? [String], !ids.isEmpty, ids.allSatisfy({ !$0.isEmpty }) else {
            throw YmuxError.message("Pass one or more guide_ids from ymux_read_goal.")
        }
        let discardComments: Bool
        if let value = args["discard_user_comments"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw YmuxError.message("discard_user_comments must be a boolean.")
            }
            discardComments = number.boolValue
        } else { discardComments = false }

        let links = Set(goal.humanActions.flatMap { LedgerMarkdown.reviewGuideIDs(in: $0) })
        let feedback = (state.supervisorUpdates ?? []).filter { $0.goalID == goal.id && $0.isReviewFeedback }
        let byGuide = Dictionary(grouping: feedback, by: \.targetReviewGuideID)
        let guides = Dictionary((goal.reviewGuides ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var deleting: [ReviewGuide] = [], kept: [Object] = [], seen: Set<String> = []
        for id in ids where seen.insert(id).inserted {
            guard let guide = guides[id] else {
                kept.append(["id": id, "name": NSNull(), "reason": "This review was deleted or is no longer available on this goal."])
                continue
            }
            if let reason = reviewDeletionBlocker(guide, links: links, feedback: byGuide[id] ?? [], discardComments: discardComments) {
                kept.append(["id": id, "name": guide.name, "reason": reason])
            } else {
                deleting.append(guide)
            }
        }
        guard !deleting.isEmpty, let index = state.goals?.firstIndex(where: { $0.id == goal.id }) else {
            removeUnusedReviewMedia(goal.id)
            return ["deleted": [Object](), "kept": kept]
        }

        let deletedIDs = Set(deleting.map(\.id))
        let removedFeedback = deleting.flatMap { byGuide[$0.id] ?? [] }
        let updateIDs = Set(removedFeedback.map(\.id))
        let eventIDs = Set(removedFeedback.compactMap(\.reviewEventID))
        let messageIDs = Set(deleting.flatMap { $0.comments.flatMap { [$0.id] + $0.replies.map(\.id) } })
        let before = state
        var updated = goal
        updated.adoptGoalReviewUnseen()
        updated.reviewGuides?.removeAll { deletedIDs.contains($0.id) }
        updated.reviewGuideOrder?.removeAll { deletedIDs.contains($0) }
        if let shown = updated.shownReviewGuideID, deletedIDs.contains(shown) { updated.shownReviewGuideID = nil }
        updated.refreshReviewUnseen()
        updated.reviewEvents?.removeAll { eventIDs.contains($0.id) }
        let removedLatestEvent = goal.reviewEvents?.last.map { eventIDs.contains($0.id) && updated.reviewReason == $0.reason } == true
        let removedLegacyReason = (goal.reviewEvents ?? []).isEmpty && !removedFeedback.isEmpty
            && Self.reviewReasons.contains { updated.reviewReason.hasPrefix($0) }
            && feedback.allSatisfy { updateIDs.contains($0.id) || $0.delivery == "delivered" }
        if removedLatestEvent || removedLegacyReason {
            let otherFeedback = (state.supervisorUpdates ?? []).contains {
                $0.goalID == goal.id && $0.isUserOrigin && !updateIDs.contains($0.id) && $0.delivery != "delivered"
            }
            updated.reviewReason = updated.reviewEvents?.last(where: { $0.delivery != "consumed" })?.reason
                ?? (otherFeedback ? "Read the remaining user feedback in your inbox" : "")
            if updated.reviewState == "pending", updated.reviewReason.isEmpty { updated.reviewState = "none" }
        }
        state.goals?[index] = updated
        state.supervisorUpdates?.removeAll { updateIDs.contains($0.id) }
        for i in state.sessions.indices where state.sessions[i].seenReview?.messages.contains(where: messageIDs.contains) == true {
            state.sessions[i].seenReview?.messages.removeAll(where: messageIDs.contains)
        }
        do { try persist("goal.reviews_deleted") } catch {
            state = before
            kept += deleting.map { ["id": $0.id, "name": $0.name, "reason": "Could not save the deletion: \(error.localizedDescription)"] }
            return ["deleted": [Object](), "kept": kept]
        }

        savingReviewFeedback.subtract(updateIDs)
        reviewSources.remove(guideIDs: deletedIDs)
        HostReviewMapping.GuideCache.shared.remove(guideIDs: deletedIDs)
        tellClients(.reviewsDeleted(deletedIDs))
        pendingReviewMediaRemoval.insert(goal.id)
        removeUnusedReviewMedia(goal.id)
        return ["deleted": deleting.map { ["id": $0.id, "name": $0.name] }, "kept": kept]
    }

    private func reviewDeletionBlocker(_ guide: ReviewGuide, links: Set<String>, feedback: [SupervisorUpdate], discardComments: Bool) -> String? {
        if links.contains(guide.id) { return "An open human action links this review. Update human_actions first." }
        if isReviewGuideViewed(guide.id) { return "The user has this review open." }
        if hasUnsentReviewDraft(guide.id) { return "The user has unsent text in this review." }
        if reviewPostsRunning.contains(guide.id) || savingReviewGuides[guide.id] != nil || reviewFileWrites[guide.id] != nil {
            return "A save or comment posting is in progress for this review. Try again when it finishes."
        }
        guard !discardComments else { return nil }
        if guide.comments.contains(where: \.awaitsPosting) { return "The user has comments waiting to be posted." }
        if feedback.contains(where: { ["Review comment", "Review reply"].contains($0.kind) && $0.delivery != "delivered" }) {
            return "A user comment or reply is still queued for delivery."
        }
        if guide.comments.contains(where: { comment in
            guard comment.status != .resolved else { return false }
            if let reply = comment.replies.last { return reply.authorID == "human" }
            return !comment.isAgent && comment.held != true
        }) { return "The lead has not answered a user comment or reply." }
        return nil
    }

    func finishReviewMediaWrite(_ goalID: String) {
        if let count = reviewMediaWrites[goalID], count > 1 { reviewMediaWrites[goalID] = count - 1 }
        else { reviewMediaWrites[goalID] = nil }
        removeUnusedReviewMedia(goalID)
    }

    /// A version may reference a file that the detached media copy has already
    /// found or written. Recheck references after the last writer has settled.
    private func removeUnusedReviewMedia(_ goalID: String) {
        guard reviewMediaWrites[goalID] == nil, pendingReviewMediaRemoval.remove(goalID) != nil,
              let folder = reviewMediaFolder(goalID) else { return }
        let guides = state.goals?.first { $0.id == goalID }?.reviewGuides ?? []
        ReviewMedia.removeUnused(in: folder, keeping: Set(guides.flatMap(\.storedMediaNames))) { error in
            pendingReviewMediaRemoval.insert(goalID)
            errorMessage = "Couldn't remove unused review media: \(error.localizedDescription)"
        }
    }
}

extension SupervisorUpdate {
    var targetReviewGuideID: String? {
        if let id = review?.guideID ?? reviewGuideID { return id }
        // Whole-guide feedback used to store the guide only on its generated opening tag.
        guard let opening = detail.split(separator: "\n", maxSplits: 1).first,
              opening.hasPrefix("<review_"), let attribute = opening.range(of: " guide=\""),
              let end = opening[attribute.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(opening[attribute.upperBound..<end])
    }
}

extension ReviewGuide {
    var storedMediaNames: Set<String> {
        var names: Set<String> = []
        for version in versions {
            for text in [version.summary, version.leastCertain, version.notVerified] + version.steps.map(\.explanation) {
                names.formUnion(ReviewMedia.storedNames(in: text))
            }
        }
        for comment in comments {
            for text in [comment.body, comment.postText ?? ""] + comment.replies.map(\.body) {
                names.formUnion(ReviewMedia.storedNames(in: text))
            }
        }
        return names
    }
}
