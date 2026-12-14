import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// What a `RemoteHost` keeps for guided reviews (docs/architecture.md, "Remote hosts").
@MainActor final class RemoteReviewState {
    /// Commands whose caller awaits the host's answer and reports a refusal itself, so
    /// `settleCommands` doesn't report it again.
    var awaited: Set<String> = []
    /// The last sources read: shown at once when the tab opens again (#291), and with a note
    /// while the host is offline.
    var sources = ReviewSourceCache()
    /// The reviews (guide IDs) each client shows (#309), and the unseen time last marked seen
    /// per review, or per goal for a whole goal's.
    var viewing: [String: Set<String>] = [:]
    var draftGuides: Set<String> = []
    var presenceSequence = 0
    var markedReplies: [String: Date] = [:]
    var observation: AnyCancellable?
    /// Downloads of review pictures in progress, by "goal/name".
    var media: [String: Task<Data?, Never>] = [:]
}

/// Guided review of the remote host's checkouts (feature `review`): the guides come with the
/// workspace (`WorkspaceGoal.reviewGuides`); the page's git source, its pictures and the
/// reviewer's actions go through the host API.
extension RemoteHost: WorkspaceReviewSources {
    /// Whether the host has guided review; a host from before it sends no guides.
    var hasReview: Bool { hello?.supports(.review) == true }
    private func requireReview() throws {
        guard hasReview else { throw YmuxError.message("Guided review needs a newer ymuxd on \(config.name); update it in Settings → Remote hosts") }
    }
    /// The guide and its goal, as this client last saw them.
    private func reviewTarget(_ guideID: String) throws -> (goal: Goal, guide: ReviewGuide) {
        try requireReview()
        guard let goal = view.state.goals?.first(where: { $0.reviewGuides?.contains { $0.id == guideID } == true }), let guide = goal.reviewGuides?.first(where: { $0.id == guideID }) else {
            throw YmuxError.message("This guide is no longer available")
        }
        return (goal, guide)
    }
    private func reviewError(_ error: Error) -> String { Self.reviewError(error, host: config.name) }
    nonisolated static func reviewError(_ error: Error, host: String) -> String {
        switch error {
        case let failure as HostAPI.Failure: return failure.message
        case HostClient.ClientError.disconnected: return "\(host) is offline"
        case HostClient.ClientError.timedOut: return "\(host) didn't answer in time"
        default: return error.localizedDescription
        }
    }

    // MARK: Reading the checkout

    public var canReadReviewSource: Bool { hasReview && link == .connected }
    public var supportsReviewPullRequest: Bool { hello?.supports(.reviewPullRequest) == true }

    public func inferredReviewPullRequest(_ guide: ReviewGuide) async throws -> ReviewPullRequest? {
        let query = HostAPI.ReviewPullRequestQuery(goalID: guide.goalID, guideID: guide.id)
        return try await client.reviewPullRequest(query).map { ReviewPullRequest(url: $0.url, number: $0.number) }
    }
    public var reviewUnavailableNote: String? {
        hello == nil || hasReview ? nil : "Guided review needs a newer ymuxd on \(config.name); update it in Settings → Remote hosts."
    }

    public func cachedReviewSource(_ guide: ReviewGuide, version: Int?) -> ReviewSource? {
        guard let number = guide.version(version)?.number else { return nil }
        return reviewState.sources.source(guideID: guide.id, version: number)
    }

    public func loadReviewSource(_ guide: ReviewGuide, version: Int?, load: Set<String>, expanded: Set<String>, commits: Set<String>,
                                 partial: @escaping @MainActor @Sendable (ReviewSource) -> Void) async -> ReviewSource {
        let shown = guide.version(version)
        func failed(_ text: String) -> ReviewSource {
            if var cached = cachedReviewSource(guide, version: version) {
                let formatter = DateFormatter(); formatter.dateStyle = .none; formatter.timeStyle = .short
                cached.notes.insert(text + "; this is the checkout as read at " + formatter.string(from: cached.loadedAt) + ".", at: 0)
                return cached
            }
            return ReviewSource(guideID: guide.id, version: shown?.number ?? 0, isLatest: shown?.number == guide.latest?.number, worktree: guide.worktree, head: shown?.head ?? "", error: text)
        }
        guard hasReview else { return failed("Guided review needs a newer ymuxd on \(config.name); update it in Settings → Remote hosts") }
        guard link == .connected else { return failed("\(config.name) is offline") }
        let ticket = reviewState.sources.begin()
        let client = self.client, name = config.name
        let read: @Sendable (Bool) async throws -> ReviewSource = { workingTree in
            let wire = try await client.reviewSource(HostAPI.ReviewSourceQuery(goalID: guide.goalID, guideID: guide.id, version: version, load: load.sorted(), commits: commits.sorted(),
                                                                               workingTree: workingTree ? nil : false))
            return await Task.detached(priority: .userInitiated) { HostReviewMapping.source(wire, guide: guide, expanded: expanded, load: load, host: name) }.value
        }
        let source: ReviewSource
        do {
            if hello?.supports(.reviewSourceWorkingTree) == true {
                // The commit side first (#291); the whole read follows it on the same
                // connection, which answers requests in order.
                let commitSide = try await read(false)
                source = await ReviewSource.phased(first: { commitSide }, second: { commitSide in
                    do { return try await read(true) } catch {
                        // The commit side stands; the page says the scan failed, as for this Mac's disk.
                        var source = commitSide
                        source.workingTreeFailed(Self.reviewError(error, host: name))
                        return source
                    }
                }, partial: { await partial($0) })
            } else {
                source = try await read(true)
            }
        } catch { return failed("ymux couldn't read the checkout from \(config.name): " + reviewError(error)) }
        if view.reviewGuide(guide.id) != nil { reviewState.sources.store(source, ticket: ticket) }
        return source
    }

    /// Stored pictures are named by their content, so once fetched a file never changes:
    /// they are kept in a folder of this Mac's own (`reviewMediaFolder`), fetched on first use.
    public func reviewMediaFolder(_ goalID: String) -> URL? {
        guard (1...64).contains(goalID.count), goalID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              config.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent("ymux-remote-review-media").appendingPathComponent(config.id).appendingPathComponent(goalID)
    }
    public func reviewMediaFile(goalID: String, name: String) async -> URL? {
        guard ReviewMedia.isName(name), let folder = reviewMediaFolder(goalID) else { return nil }
        let file = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard hasReview, link == .connected else { return nil }
        let key = goalID + "/" + name
        if let running = reviewState.media[key] { return await receiveReviewMedia(running, key: key, folder: folder, file: file) }
        let client = self.client
        let task = Task.detached(priority: .userInitiated) { () -> Data? in
            guard let data = try? await client.reviewMedia(goalID: goalID, name: name), data.count <= ReviewMedia.videoLimit,
                  // The name is the content's SHA-256: anything else isn't the picture the guide shows.
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == String(name.prefix(64)) else { return nil }
            return data
        }
        reviewState.media[key] = task
        return await receiveReviewMedia(task, key: key, folder: folder, file: file)
    }

    private func receiveReviewMedia(_ task: Task<Data?, Never>, key: String, folder: URL, file: URL) async -> URL? {
        let data = await task.value
        reviewState.media[key] = nil
        guard !task.isCancelled, let data else { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !FileManager.default.fileExists(atPath: file.path) { try data.write(to: file, options: .atomic) }
            return file
        } catch { return nil }
    }

    // MARK: The reviewer's actions

    /// Queues a review command; the host's refusal is told to the client (`onCommandFailed`).
    private func sendReview(_ command: HostAPI.ReviewCommand) {
        let client = self.client
        Task { await client.send(.review(command)) }
    }
    /// Queues a review command and waits for the host's answer, however long the command
    /// waits to be sent (offline, it is sent on reconnect). Throws the host's refusal, or when
    /// the command was taken off the waiting list.
    private func awaitReview(_ command: HostAPI.ReviewCommand) async throws -> HostAPI.CommandResult {
        let id = command.requestID
        reviewState.awaited.insert(id)
        await client.send(.review(command))
        while true {
            let progress = await client.progress(of: id)
            switch progress.outcome {
            case .done(let result)?: return result
            case .failed(let failure)?: throw YmuxError.message(failure.message)
            case nil:
                guard progress.queued else { reviewState.awaited.remove(id); throw YmuxError.message("Not sent: it was taken off the waiting list") }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    /// Waits a little for the view to show what a command made, so the page shows it when the
    /// command's caller returns. The host's change event follows its answer within a batch.
    func awaitWorkspaceEcho(_ shown: (WorkspaceView) -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !shown(view), Date() < deadline { try? await Task.sleep(nanoseconds: 30_000_000) }
    }

    public func postReviewComment(guideID: String, version: Int, stepID: String?, anchor: ReviewAnchor?, context: Int?, text: String, keep: Bool, now: Date) async throws -> ReviewComment {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Comments must contain 1–\(ReviewGuides.commentLimit.formatted()) characters") }
        let goal = try reviewTarget(guideID).goal
        let result = try await awaitReview(.comment(HostAPI.ReviewCommentPost(goalID: goal.id, guideID: guideID, version: version, stepID: stepID, anchor: anchor.map { HostReviewMapping.wire($0) },
                                                                              context: context, text: text, keep: keep ? true : nil, requestID: UUID().uuidString)))
        let id = result.entryID ?? ""
        await awaitWorkspaceEcho { $0.reviewGuide(guideID)?.comment(id) != nil }
        if let shown = view.reviewGuide(guideID)?.comment(id) { return shown }
        var comment = ReviewComment(version: version, stepID: stepID, anchor: anchor, authorID: "human", body: text, createdAt: now)
        comment.id = id; comment.context = context; if keep { comment.held = true }
        return comment
    }
    public func replyToReviewComment(guideID: String, commentID: String, text: String, now: Date) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Replies must contain 1–\(ReviewGuides.commentLimit.formatted()) characters") }
        let goal = try reviewTarget(guideID).goal
        let result = try await awaitReview(.reply(HostAPI.ReviewReplyPost(goalID: goal.id, guideID: guideID, commentID: commentID, text: text, requestID: UUID().uuidString)))
        let id = result.entryID ?? ""
        await awaitWorkspaceEcho { $0.reviewGuide(guideID)?.comment(commentID)?.replies.contains { $0.id == id } == true }
    }
    public func sendKeptReviewComment(guideID: String, commentID: String, now: Date) async throws {
        let goal = try reviewTarget(guideID).goal
        _ = try await awaitReview(.sendKept(HostAPI.ReviewKeptSend(goalID: goal.id, guideID: guideID, commentID: commentID, requestID: UUID().uuidString)))
        await awaitWorkspaceEcho { $0.reviewGuide(guideID)?.comment(commentID)?.held != true }
    }
    /// Editing and deleting comments to post (#285, #286) need a host that has them.
    private func requireReviewEdit(_ what: String) throws {
        guard hello?.supports(.reviewEdit) == true else { throw YmuxError.message("\(what) needs a newer ymuxd on \(config.name); update it in Settings → Remote hosts") }
    }
    public func editReviewComment(guideID: String, commentID: String, text: String, now: Date) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Comments must contain 1–\(ReviewGuides.commentLimit.formatted()) characters") }
        let goal = try reviewTarget(guideID).goal
        try requireReviewEdit("Editing a comment to post")
        _ = try await awaitReview(.edit(HostAPI.ReviewCommentEdit(goalID: goal.id, guideID: guideID, commentID: commentID, text: text, requestID: UUID().uuidString)))
        await awaitWorkspaceEcho { $0.reviewGuide(guideID)?.comment(commentID)?.textToPost == text }
    }
    public func deleteReviewComment(guideID: String, commentID: String, now: Date) throws {
        guard try reviewTarget(guideID).guide.comment(commentID)?.canDelete == true else { throw YmuxError.message("Only your comments kept to post can be deleted") }
        try requireReviewEdit("Deleting a comment to post")
        try change(guideID, "deleted", commentID: commentID)
    }
    public func requestReviewGuideUpdate(guideID: String, detail: String, now: Date) async throws {
        let goal = try reviewTarget(guideID).goal
        _ = try await awaitReview(.requestUpdate(HostAPI.ReviewUpdateRequest(goalID: goal.id, guideID: guideID, detail: detail, requestID: UUID().uuidString)))
        await awaitWorkspaceEcho { $0.reviewGuide(guideID)?.updateRequestedAt != nil }
    }

    private func change(_ guideID: String, _ change: String, commentID: String? = nil, stepID: String? = nil, on: Bool? = nil, fingerprint: String? = nil, name: String? = nil) throws {
        let goal = try reviewTarget(guideID).goal
        sendReview(.set(HostAPI.ReviewChange(goalID: goal.id, guideID: guideID, change: change, commentID: commentID, stepID: stepID, on: on, fingerprint: fingerprint, name: name, requestID: UUID().uuidString)))
    }
    /// A host before #320 refuses `renamed`, so the Mac offers Rename only on a host that lists it.
    public var reviewRenameUnavailable: String? {
        tracking.access(.host)
        return hello?.supports(.reviewNames) == true ? nil : "Update ymux on \(config.name) to rename its reviews (Settings → Remote hosts)."
    }
    /// The host keeps the name; the sidebar shows it once the guide comes back changed.
    public func renameReviewGuide(_ guideID: String, to name: String?, now: Date) throws {
        if let reason = reviewRenameUnavailable { throw YmuxError.message(reason + " Nothing was changed.") }
        let guide = try reviewTarget(guideID).guide
        guard guide.userTitle != guide.userTitle(for: name) else { return }
        try change(guideID, "renamed", name: ReviewGuide.normalizedName(name ?? "").isEmpty ? nil : name)
    }
    /// A host before #323 refuses `hidden`, so the Mac offers Hide only on a host that lists it.
    public var reviewHideUnavailable: String? {
        tracking.access(.host)
        return hello?.supports(.reviewHide) == true ? nil : "Update ymux on \(config.name) to hide its reviews (Settings → Remote hosts)."
    }
    /// The host keeps it; the sidebar follows once the guide comes back changed. Showing a
    /// review again is refused too: an older host has none hidden.
    public func setReviewGuideHidden(_ guideID: String, _ hidden: Bool, now: Date) throws {
        if let reason = reviewHideUnavailable { throw YmuxError.message(reason + " Nothing was changed.") }
        let guide = try reviewTarget(guideID).guide
        guard (guide.hiddenAt != nil) != hidden else { return }
        try change(guideID, "hidden", on: hidden)
    }
    /// Posting and proofreading (#452) need a host that has them, and posting needs it online:
    /// unlike a comment, a post isn't queued to go out later.
    public var reviewPostUnavailable: String? {
        tracking.access(.host)
        if hello?.supports(.reviewPost) != true { return "Update ymux on \(config.name) to post comments and ask for suggestions (Settings → Remote hosts)." }
        return link == .connected ? nil : "\(config.name) is offline."
    }
    public func prepareReviewPost(guideID: String) async throws -> ReviewPostPlan {
        let goal = try reviewTarget(guideID).goal
        if let reason = reviewPostUnavailable { throw YmuxError.message(reason) }
        do { return try await client.reviewPostPlan(HostAPI.ReviewPostQuery(goalID: goal.id, guideID: guideID)) } catch { throw YmuxError.message(reviewError(error)) }
    }
    public func postReviewComments(_ plan: ReviewPostPlan, now: Date) async throws -> ReviewPostResult {
        let goal = try reviewTarget(plan.guideID).goal
        if let reason = reviewPostUnavailable { throw YmuxError.message(reason + " Nothing was posted.") }
        let result: ReviewPostResult
        do { result = try await client.reviewPost(HostAPI.ReviewPostRequest(goalID: goal.id, plan: plan)) } catch {
            // A post whose answer didn't come back may still have gone out: Post again finds it.
            if case HostClient.ClientError.timedOut = error { throw YmuxError.message("\(config.name) didn't answer in time. The review may have been posted; post again to check, which won't post it twice.") }
            throw YmuxError.message(reviewError(error))
        }
        let ids = Set(plan.items.map(\.commentID))
        await awaitWorkspaceEcho { view in (view.reviewGuide(plan.guideID)?.comments ?? []).filter { ids.contains($0.id) }.allSatisfy { $0.postedAt != nil } }
        return result
    }
    public func requestReviewProofread(guideID: String, commentIDs: [String], now: Date) async throws {
        let goal = try reviewTarget(guideID).goal
        if hello?.supports(.reviewPost) != true { throw YmuxError.message("Update ymux on \(config.name) to ask for suggestions (Settings → Remote hosts).") }
        _ = try await awaitReview(.proofread(HostAPI.ReviewProofreadRequest(goalID: goal.id, guideID: guideID, commentIDs: commentIDs, requestID: UUID().uuidString)))
        await awaitWorkspaceEcho { view in
            let comments = view.reviewGuide(guideID)?.comments ?? []
            return comments.contains { $0.proofreadAt != nil && (commentIDs.isEmpty || commentIDs.contains($0.id)) }
        }
    }
    public var reviewReorderUnavailable: String? {
        tracking.access(.host)
        if hello?.supports(.reviewReorder) != true { return "Update ymux on \(config.name) to reorder its reviews (Settings → Remote hosts)." }
        return link == .connected ? nil : "\(config.name) is offline."
    }

    @discardableResult
    public func setReviewGuideOrder(goalID: String, guideIDs: [String], expectedOrder: [String]) async throws -> Bool {
        if let reason = reviewReorderUnavailable { throw YmuxError.message(reason) }
        let command = HostAPI.ReviewReorder(goalID: goalID, guideIDs: guideIDs, expectedOrder: expectedOrder, requestID: UUID().uuidString)
        do {
            let result = try await awaitReview(.reorder(command))
            return !result.duplicate
        } catch {
            // Refresh from the owner after a rejection. The UI never applies an optimistic order.
            try? await client.refresh()
            throw error
        }
    }

    public func setReviewCommentResolved(guideID: String, commentID: String, resolved: Bool, now: Date) throws { try change(guideID, "resolved", commentID: commentID, on: resolved) }
    public func setReviewCommentAdopted(guideID: String, commentID: String, adopted: Bool, now: Date) throws { try change(guideID, "adopted", commentID: commentID, on: adopted) }
    public func dismissReviewComment(guideID: String, commentID: String, now: Date) throws { try change(guideID, "dismissed", commentID: commentID) }
    public func setReviewStepViewed(guideID: String, stepID: String, fingerprint: String?) throws { try change(guideID, "viewed", stepID: stepID, fingerprint: fingerprint) }
    public func setReviewGuideRemoved(_ guideID: String, _ removed: Bool, now: Date) throws {
        let (goal, guide) = try reviewTarget(guideID)
        guard (guide.removedAt != nil) != removed else { return }
        // A host before #309 keeps one guide on its Review tab's list and would refuse.
        if removed, goal.listedReviewGuides.count < 2, hello?.supports(.reviewSidebar) != true {
            throw YmuxError.message("Update ymux on \(config.name) to mark a goal's last review done (Settings → Remote hosts). Nothing was changed.")
        }
        try change(guideID, "removed", on: removed)
    }
    public func showReviewGuide(_ guideID: String) {
        guard let target = try? reviewTarget(guideID), target.goal.shownReviewGuideID != guideID else { return }
        try? change(guideID, "shown")
    }
    /// Clears all of the goal's unseen review replies on the host, once per reply time.
    public func markGoalRepliesSeen(_ id: String) {
        guard hasReview, let goal = view.state.goals?.first(where: { $0.id == id }), let unseen = goal.unseenReplyAt, reviewState.markedReplies[id] != unseen else { return }
        reviewState.markedReplies[id] = unseen
        sendReview(.set(HostAPI.ReviewChange(goalID: id, guideID: "", change: "repliesSeen", requestID: UUID().uuidString)))
    }
    /// Clears one review's unseen mark on the host (#309), once per mark. A host before #309
    /// doesn't read the guide and clears the goal's, the only mark it has.
    public func markReviewGuideSeen(_ guideID: String) {
        guard let (goal, guide) = try? reviewTarget(guideID), let unseen = goal.reviewUnseenAt(guide), reviewState.markedReplies[guideID] != unseen else { return }
        reviewState.markedReplies[guideID] = unseen
        sendReview(.set(HostAPI.ReviewChange(goalID: goal.id, guideID: guideID, change: "repliesSeen", requestID: UUID().uuidString)))
    }

    /// The reviews a client shows (`reportViewing`, guide IDs): one that opens is marked seen,
    /// and so is a reply or version that arrives while it shows, as on the host itself.
    func reviewsViewed(client: String, _ reviews: Set<String>) {
        let before = reviewState.viewing[client] ?? []
        reviewState.viewing[client] = reviews.isEmpty ? nil : reviews
        if reviews != before { syncReviewPresence() }
        for id in reviews.subtracting(before).sorted() { markReviewGuideSeen(id) }
        let watching = !reviewState.viewing.isEmpty
        if watching, reviewState.observation == nil {
            // `changes` fires before the view is swapped in; look once it is.
            reviewState.observation = changes.sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    for id in self.reviewState.viewing.values.reduce(into: Set<String>(), { $0.formUnion($1) }).sorted() { self.markReviewGuideSeen(id) }
                }
            }
        } else if !watching { reviewState.observation = nil }
    }

    public func reportReviewDraft(guideID: String, hasText: Bool) {
        if hasText, view.reviewGuide(guideID) != nil {
            guard reviewState.draftGuides.insert(guideID).inserted else { return }
        } else {
            guard reviewState.draftGuides.remove(guideID) != nil else { return }
        }
        syncReviewPresence()
    }

    func syncReviewPresence() {
        guard link == .connected, hello?.supports(.reviewPresence) == true else { return }
        reviewState.presenceSequence += 1
        let viewing = reviewState.viewing.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        let presence = HostAPI.ReviewPresence(sequence: reviewState.presenceSequence, viewing: viewing.sorted(), drafts: reviewState.draftGuides.sorted())
        let client = self.client
        Task { try? await client.reportReviewPresence(presence) }
    }

    /// Drops caches once the host's workspace confirms that the guide is gone.
    @discardableResult
    func removeDeletedReviews(previous: WorkspaceView) -> Set<String> {
        var removed: Set<String> = []
        let goals = view.state.goals ?? []
        let old = previous.state.goals ?? []
        let previousGoals = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for goal in goals {
            guard let before = previousGoals[goal.id]?.reviewGuides, before != goal.reviewGuides else { continue }
            let remaining = goal.reviewGuides ?? []
            let remainingIDs = Set(remaining.map(\.id))
            let deleted = before.filter { !remainingIDs.contains($0.id) }
            guard !deleted.isEmpty else { continue }
            removed.formUnion(deleted.map(\.id))
            guard let folder = reviewMediaFolder(goal.id) else { continue }
            let liveMedia = Set(remaining.flatMap(\.storedMediaNames))
            let unused = Set(deleted.flatMap(\.storedMediaNames)).subtracting(liveMedia)
            for name in unused { reviewState.media[goal.id + "/" + name]?.cancel() }
            ReviewMedia.removeUnused(in: folder, keeping: liveMedia) { _ in }
        }
        guard !removed.isEmpty else { return [] }
        reviewState.sources.remove(guideIDs: removed)
        for id in removed { reviewState.markedReplies[id] = nil }
        reviewState.draftGuides.subtract(removed)
        for client in Array(reviewState.viewing.keys) { reviewState.viewing[client]?.subtract(removed) }
        return removed
    }

    /// How the waiting list names a review command.
    static func describeReview(_ command: HostAPI.ReviewCommand) -> (goalID: String?, title: String, text: String) {
        switch command {
        case .comment(let p): return (p.goalID, p.keep == true ? "Review comment to post later" : "Review comment", p.text)
        case .reply(let p): return (p.goalID, "Review reply", p.text)
        case .sendKept(let p): return (p.goalID, "Send a kept review comment", "")
        case .requestUpdate(let p): return (p.goalID, "Ask for a guide update", "")
        case .edit(let p): return (p.goalID, "Edit a review comment to post", p.text)
        case .reorder(let p): return (p.goalID, "Reorder reviews", "")
        case .proofread(let p): return (p.goalID, "Ask for suggestions on comments to post", "")
        case .set(let p):
            let title: String = switch p.change {
            case "resolved": p.on == false ? "Reopen a review comment" : "Resolve a review comment"
            case "adopted": p.on == false ? "Take back an adopted comment" : "Adopt an agent's comment"
            case "dismissed": "Dismiss an agent's comment"
            case "deleted": "Delete a comment kept to post"
            case "viewed": p.fingerprint == nil ? "Mark a review step not viewed" : "Mark a review step viewed"
            case "removed": p.on == false ? "Bring back a review" : "Mark a review done"
            case "shown": "Show a review guide"
            case "repliesSeen": "Mark review replies seen"
            case "renamed": p.name == nil ? "Reset a review's name" : "Rename a review"
            case "hidden": p.on == false ? "Show a review in the sidebar" : "Hide a review"
            default: "Review: " + p.change
            }
            return (p.goalID, title, p.name ?? "")
        }
    }
}
