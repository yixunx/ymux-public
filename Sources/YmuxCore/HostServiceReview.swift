import Foundation
import YmuxProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A `review.*` request (protocol 2, feature `review`; docs/host-api.md, "Review (v2)"),
/// decoded for its method.
enum HostReviewRequest: Sendable {
    case source(HostAPI.ReviewSourceQuery), pullRequest(HostAPI.ReviewPullRequestQuery), media(HostAPI.ReviewMediaQuery), command(HostAPI.ReviewCommand)
    /// Posting to the pull request (#452): not queued commands, as each try reads GitHub again.
    case postPlan(HostAPI.ReviewPostQuery), post(HostAPI.ReviewPostRequest)

    init(_ method: HostAPI.Method, data: Data, decoder: JSONDecoder) throws {
        func params<P: Decodable>(_ type: P.Type) throws -> P { try decoder.decode(HostRequestParams<P>.self, from: data).params }
        switch method {
        case .reviewSource: self = .source(try params(HostAPI.ReviewSourceQuery.self))
        case .reviewPullRequest: self = .pullRequest(try params(HostAPI.ReviewPullRequestQuery.self))
        case .reviewMedia: self = .media(try params(HostAPI.ReviewMediaQuery.self))
        case .reviewComment: self = .command(.comment(try params(HostAPI.ReviewCommentPost.self)))
        case .reviewReply: self = .command(.reply(try params(HostAPI.ReviewReplyPost.self)))
        case .reviewSendKept: self = .command(.sendKept(try params(HostAPI.ReviewKeptSend.self)))
        case .reviewRequestUpdate: self = .command(.requestUpdate(try params(HostAPI.ReviewUpdateRequest.self)))
        case .reviewSet: self = .command(.set(try params(HostAPI.ReviewChange.self)))
        case .reviewEdit: self = .command(.edit(try params(HostAPI.ReviewCommentEdit.self)))
        case .reviewReorder: self = .command(.reorder(try params(HostAPI.ReviewReorder.self)))
        case .reviewProofread: self = .command(.proofread(try params(HostAPI.ReviewProofreadRequest.self)))
        case .reviewPostPlan: self = .postPlan(try params(HostAPI.ReviewPostQuery.self))
        case .reviewPost: self = .post(try params(HostAPI.ReviewPostRequest.self))
        default: throw HostAPI.Failure(.unknownMethod, "Not a review method: \(method.rawValue)")
        }
    }
}

/// Guided review on this host: the Review tab's reads run git here, and its commands take
/// the Mac UI's own paths (`postReviewComment`, `replyToReviewComment`, …), so the lead
/// gets the same messages as from the host's own window.
extension HostService {
    func review(_ request: HostReviewRequest) async throws -> any Encodable & Sendable {
        switch request {
        case .source(let query): return try await reviewSource(query)
        case .pullRequest(let query): return try await reviewPullRequest(query)
        case .media(let query): return try reviewMedia(query)
        case .command(let command): return try await reviewCommand(command)
        case .postPlan(let query):
            let guide = try reviewGuide(goalID: query.goalID, guideID: query.guideID).guide
            return try await model.prepareReviewPost(guideID: guide.id)
        case .post(let request):
            _ = try reviewGuide(goalID: request.goalID, guideID: request.plan.guideID)
            return try await model.postReviewComments(request.plan)
        }
    }

    /// The goal's guide, or `not_found` (also for a guide of another goal).
    private func reviewGuide(goalID: String, guideID: String) throws -> (goal: Goal, guide: ReviewGuide) {
        guard let goal = model.state.goals?.first(where: { $0.id == goalID }) else { throw HostAPI.Failure(.notFound, "No goal \(goalID)") }
        guard let guide = goal.reviewGuides?.first(where: { $0.id == guideID }) else { throw HostAPI.Failure(.notFound, "Goal \(goalID) has no review guide \(guideID)") }
        return (goal, guide)
    }

    // MARK: Reads

    /// `ReviewSource.read` off the main actor, within the remote content budget; the
    /// client highlights it.
    func reviewSource(_ q: HostAPI.ReviewSourceQuery) async throws -> HostAPI.ReviewSource {
        let guide = try reviewGuide(goalID: q.goalID, guideID: q.guideID).guide
        let host = hostName
        return await Task.detached(priority: .userInitiated) {
            let source = ReviewSource.read(guide, version: q.version, load: Set(q.load), commits: Set(q.commits), budget: HostAPI.ReviewSource.contentBudget, workingTree: q.workingTree ?? true)
            return HostReviewMapping.wire(source, host: host)
        }.value
    }

    /// Infers a display link off the main actor, using only the guide's checkout and the
    /// host's credentials. Bound the whole lookup because the connection queues requests.
    func reviewPullRequest(_ q: HostAPI.ReviewPullRequestQuery) async throws -> HostAPI.ReviewPullRequest? {
        guard features.contains(HostAPI.Feature.reviewPullRequest.rawValue) else {
            throw HostAPI.Failure(.unknownMethod, "This host does not offer review.pullRequest")
        }
        let worktree = try reviewGuide(goalID: q.goalID, guideID: q.guideID).guide.worktree
        return try await Task.detached(priority: .utility) {
            try GitWorktree.pullRequest(forCheckout: worktree, timeout: 6).map {
                HostAPI.ReviewPullRequest(url: $0.url, number: $0.number)
            }
        }.value
    }

    /// Part of a picture or video one of the goal's guides shows: a content-named file
    /// (`ReviewMedia.isName`) directly in the goal's own media folder, a regular file and no
    /// symbolic link, that a step of one of its guides references. Anything else is
    /// `not_found`, the same for every refusal. Reads change nothing.
    func reviewMedia(_ q: HostAPI.ReviewMediaQuery) throws -> HostAPI.AttachmentChunk {
        let missing = HostAPI.Failure(.notFound, "This goal's guides show no picture \(q.name)")
        guard ReviewMedia.isName(q.name), let goal = model.state.goals?.first(where: { $0.id == q.goalID }) else { throw missing }
        let reference = ReviewMedia.scheme + ":" + q.name
        guard (goal.reviewGuides ?? []).contains(where: { $0.versions.contains { $0.steps.contains { $0.explanation.contains(reference) } } }),
              let folder = model.reviewMediaFolder(goal.id)?.resolvingSymlinksInPath() else { throw missing }
        let file = folder.appendingPathComponent(q.name)
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw missing }
        let offset = q.offset ?? 0, length = min(q.length ?? HostAPI.AttachmentChunk.maximumLength, HostAPI.AttachmentChunk.maximumLength)
        guard offset >= 0, length > 0 else { throw HostAPI.Failure(.badRequest, "offset must be 0 or more and length more than 0") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        guard offset <= size else { throw HostAPI.Failure(.badRequest, "offset is past the end of the file (\(size) bytes)") }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: length) ?? Data()
        return HostAPI.AttachmentChunk(goalID: goal.id, path: q.name, type: ReviewMedia.mimeType(q.name), size: size, offset: offset, data: data)
    }

    // MARK: Commands

    /// Comments and replies take the request ID as their own, saved with the rest of the
    /// command, so a resent request finds what it made (`duplicate`). The other commands set
    /// a state and are idempotent by their value.
    func reviewCommand(_ command: HostAPI.ReviewCommand) async throws -> HostAPI.CommandResult {
        guard let id = UUID(uuidString: command.requestID)?.uuidString else { throw HostAPI.Failure(.badRequest, "requestID must be a UUID") }
        switch command {
        case .comment(let p):
            if let earlier = reviewComment(id) {
                guard earlier.guide == p.guideID, earlier.comment.authorID == "human" else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
                return HostAPI.CommandResult(outcome: earlier.comment.held == true ? "kept" : "posted", duplicate: true, entryID: id, goalID: p.goalID)
            }
            guard reviewReply(id) == nil else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
            _ = try reviewGuide(goalID: p.goalID, guideID: p.guideID)
            let keep = p.keep == true
            let comment = try await model.postReviewComment(guideID: p.guideID, version: p.version, stepID: p.stepID, anchor: p.anchor.map(HostReviewMapping.anchor),
                                                            context: p.context, text: p.text, keep: keep, now: Date(), id: id)
            return HostAPI.CommandResult(outcome: keep ? "kept" : "posted", duplicate: false, entryID: comment.id, goalID: p.goalID)
        case .reply(let p):
            if let earlier = reviewReply(id) {
                guard earlier.guide == p.guideID, earlier.comment == p.commentID else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
                return HostAPI.CommandResult(outcome: "replied", duplicate: true, entryID: id, goalID: p.goalID)
            }
            guard reviewComment(id) == nil else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
            _ = try reviewGuide(goalID: p.goalID, guideID: p.guideID)
            try await model.replyToReviewComment(guideID: p.guideID, commentID: p.commentID, text: p.text, now: Date(), id: id)
            return HostAPI.CommandResult(outcome: "replied", duplicate: false, entryID: id, goalID: p.goalID)
        case .sendKept(let p):
            let guide = try reviewGuide(goalID: p.goalID, guideID: p.guideID).guide
            // Sent already (by this request, or before it): nothing to do again.
            if let comment = guide.comment(p.commentID), comment.authorID == "human", comment.held != true {
                return HostAPI.CommandResult(outcome: "sent", duplicate: true, entryID: comment.id, goalID: p.goalID)
            }
            try await model.sendKeptReviewComment(guideID: p.guideID, commentID: p.commentID)
            return HostAPI.CommandResult(outcome: "sent", duplicate: false, entryID: p.commentID, goalID: p.goalID)
        case .requestUpdate(let p):
            let guide = try reviewGuide(goalID: p.goalID, guideID: p.guideID).guide
            // A request waits for the lead's next version, which clears it; the page offers no second one meanwhile.
            if guide.updateRequestedAt != nil { return HostAPI.CommandResult(outcome: "requested", duplicate: true, goalID: p.goalID) }
            try await model.requestReviewGuideUpdate(guideID: p.guideID, detail: p.detail)
            return HostAPI.CommandResult(outcome: "requested", duplicate: false, goalID: p.goalID)
        case .reorder(let p):
            guard model.state.goals?.contains(where: { $0.id == p.goalID }) == true else {
                throw HostAPI.Failure(.notFound, "No goal \(p.goalID)")
            }
            let changed = try model.setReviewGuideOrder(goalID: p.goalID, guideIDs: p.guideIDs, expectedOrder: p.expectedOrder)
            return HostAPI.CommandResult(outcome: "reordered", duplicate: !changed, goalID: p.goalID)
        case .set(let p):
            return try reviewChange(p)
        case .proofread(let p):
            let guide = try reviewGuide(goalID: p.goalID, guideID: p.guideID).guide
            // A resent request finds the lead still answering every comment it named.
            let named = p.commentIDs.isEmpty ? Coordinator.commentsToPost(guide) : p.commentIDs.compactMap { guide.comment($0) }
            if !named.isEmpty, p.commentIDs.isEmpty || named.count == p.commentIDs.count, named.allSatisfy({ $0.proofreadPending() }) {
                return HostAPI.CommandResult(outcome: "requested", duplicate: true, goalID: p.goalID)
            }
            try await model.requestReviewProofread(guideID: p.guideID, commentIDs: p.commentIDs)
            return HostAPI.CommandResult(outcome: "requested", duplicate: false, goalID: p.goalID)
        case .edit(let p):
            let guide = try reviewGuide(goalID: p.goalID, guideID: p.guideID).guide
            guard let comment = guide.comment(p.commentID) else { throw HostAPI.Failure(.notFound, "This guide has no comment \(p.commentID)") }
            // Set by value: a repeated request finds the text already there.
            if comment.textToPost == p.text.trimmingCharacters(in: .whitespacesAndNewlines), comment.canEditForPosting {
                return HostAPI.CommandResult(outcome: "edited", duplicate: true, entryID: comment.id, goalID: p.goalID)
            }
            try await model.editReviewComment(guideID: p.guideID, commentID: p.commentID, text: p.text)
            return HostAPI.CommandResult(outcome: "edited", duplicate: false, entryID: p.commentID, goalID: p.goalID)
        }
    }

    private func reviewChange(_ p: HostAPI.ReviewChange) throws -> HostAPI.CommandResult {
        func done(_ duplicate: Bool) -> HostAPI.CommandResult { HostAPI.CommandResult(outcome: "updated", duplicate: duplicate, goalID: p.goalID) }
        if p.change == "repliesSeen" {
            // With a guide (feature `review.sidebar`, #309), that review; without one, all of the goal's.
            if !p.guideID.isEmpty {
                let (goal, guide) = try reviewGuide(goalID: p.goalID, guideID: p.guideID)
                guard goal.reviewUnseenAt(guide) != nil else { return done(true) }
                model.markReviewGuideSeen(guide.id)
                return done(false)
            }
            guard let goal = model.state.goals?.first(where: { $0.id == p.goalID }) else { throw HostAPI.Failure(.notFound, "No goal \(p.goalID)") }
            guard goal.unseenReplyAt != nil || goal.reviewGuides?.contains(where: { $0.unseenAt != nil }) == true else { return done(true) }
            model.markGoalRepliesSeen(goal.id)
            return done(false)
        }
        let (goal, guide) = try reviewGuide(goalID: p.goalID, guideID: p.guideID)
        func comment() throws -> ReviewComment {
            guard let id = p.commentID, let comment = guide.comment(id) else { throw HostAPI.Failure(.notFound, "This guide has no comment \(p.commentID ?? "")") }
            return comment
        }
        let on = p.on ?? true
        switch p.change {
        case "resolved":
            let c = try comment()
            guard (c.resolvedAt != nil) != on else { return done(true) }
            try model.setReviewCommentResolved(guideID: guide.id, commentID: c.id, resolved: on)
        case "adopted":
            let c = try comment()
            guard (c.adoptedAt != nil) != on else { return done(true) }
            try model.setReviewCommentAdopted(guideID: guide.id, commentID: c.id, adopted: on)
        case "dismissed":
            let c = try comment()
            guard c.dismissedAt == nil else { return done(true) }
            try model.dismissReviewComment(guideID: guide.id, commentID: c.id)
        case "deleted":
            // Deleted already (a repeated request) is done; the coordinator refuses any comment that isn't the reviewer's kept one.
            guard let id = p.commentID, !id.isEmpty else { throw HostAPI.Failure(.badRequest, "deleted needs commentID") }
            guard guide.comment(id) != nil else { return done(true) }
            try model.deleteReviewComment(guideID: guide.id, commentID: id)
        case "viewed":
            guard let step = p.stepID, !step.isEmpty else { throw HostAPI.Failure(.badRequest, "viewed needs stepID") }
            guard guide.viewed[step] != p.fingerprint else { return done(true) }
            try model.setReviewStepViewed(guideID: guide.id, stepID: step, fingerprint: p.fingerprint)
        case "removed":
            guard (guide.removedAt != nil) != on else { return done(true) }
            try model.setReviewGuideRemoved(guide.id, on)
        case "renamed":
            // By value (#320): the name the host would keep, compared with the one it has.
            guard guide.userTitle != guide.userTitle(for: p.name) else { return done(true) }
            try model.renameReviewGuide(guide.id, to: p.name)
        case "hidden":
            guard (guide.hiddenAt != nil) != on else { return done(true) }
            try model.setReviewGuideHidden(guide.id, on)
        case "shown":
            guard goal.shownReviewGuideID != guide.id else { return done(true) }
            model.showReviewGuide(guide.id)
        default:
            throw HostAPI.Failure(.badRequest, "Unknown review change \(p.change)")
        }
        return done(false)
    }

    /// The comment, or reply, an earlier request with this ID made, with its guide.
    private func reviewComment(_ id: String) -> (guide: String, comment: ReviewComment)? {
        for goal in model.state.goals ?? [] { for guide in goal.reviewGuides ?? [] { if let c = guide.comment(id) { return (guide.id, c) } } }
        return nil
    }
    private func reviewReply(_ id: String) -> (guide: String, comment: String)? {
        for goal in model.state.goals ?? [] {
            for guide in goal.reviewGuides ?? [] { for c in guide.comments where c.replies.contains(where: { $0.id == id }) { return (guide.id, c.id) } }
        }
        return nil
    }
}
