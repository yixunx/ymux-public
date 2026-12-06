import Foundation

/// Guided reviews (#188): the lead's tools and the reviewer's actions. Git runs
/// off the main actor; state changes happen on it and save before returning.
@MainActor extension Coordinator {
    public func reviewGuide(_ id: String) -> ReviewGuide? { view.reviewGuide(id) }
    func reviewGuidePosition(_ id: String) -> (goal: Int, guide: Int)? {
        for (g, goal) in (state.goals ?? []).enumerated() { if let i = goal.reviewGuides?.firstIndex(where: { $0.id == id }) { return (g, i) } }
        return nil
    }
    func reviewCommentPosition(_ commentID: String) -> (goal: Int, guide: Int, comment: Int)? {
        for (g, goal) in (state.goals ?? []).enumerated() {
            for (i, guide) in (goal.reviewGuides ?? []).enumerated() { if let c = guide.comments.firstIndex(where: { $0.id == commentID }) { return (g, i, c) } }
        }
        return nil
    }

    // MARK: Tools

    func reviewTool(_ name: String, manager: Session, args: Object) async throws -> Any {
        switch name {
        case "ymux_review_diff": return try await reviewDiffTool(manager: manager, args: args)
        case "ymux_reorder_reviews": return try reorderReviews(manager: manager, args: args)
        case "ymux_save_review_guide": return try await saveReviewGuideTool(manager: manager, args: args)
        case "ymux_reply_review_comment": return try await replyReviewCommentTool(manager: manager, args: args)
        case "ymux_read_review_comment": return try readReviewCommentTool(manager: manager, args: args)
        case "ymux_review_comments_to_post": return try commentsToPostTool(manager: manager, args: args)
        case "ymux_mark_review_comments_posted": return try await markCommentsPostedTool(manager: manager, args: args)
        default: throw YmuxError.message("Unknown review tool")
        }
    }

    /// Compare and save without suspending, so another tool cannot change the order
    /// between validation and persistence.
    func reorderReviews(manager: Session, args: Object) throws -> Object {
        let goal = try ownedGoal(string(args["goal_id"]), managerID: manager.id)
        try ensureGoalNotMoving(goal.id)
        guard let desired = args["guide_ids"] as? [String], let expected = args["expected_order"] as? [String] else {
            throw YmuxError.message("Pass guide_ids and expected_order as arrays of guide IDs from ymux_read_goal.")
        }
        let desiredIDs = Set(desired), expectedIDs = Set(expected)
        guard desiredIDs.count == desired.count, expectedIDs.count == expected.count else {
            throw YmuxError.message("Guide IDs must be distinct within each array.")
        }
        let current = goal.orderedReviewGuides.map(\.id)
        let currentIDs = Set(current)
        guard desiredIDs == currentIDs, expectedIDs == currentIDs else {
            throw YmuxError.message("Include every current guide exactly once in both arrays, including hidden and done guides. Exclude deleted guides. Read ymux_read_goal again.")
        }
        guard expected == current else {
            throw YmuxError.message("Review order changed. Read ymux_read_goal and reconsider the ordering before retrying.")
        }
        guard current.count >= 2 else { throw YmuxError.message("Choose a goal with at least two guided reviews.") }
        if goal.reviewGuideOrder != nil, current == desired { return ["changed": false, "guide_ids": current] }

        guard let index = state.goals?.firstIndex(where: { $0.id == goal.id }) else { throw YmuxError.message("Unknown goal") }
        state.goals?[index].reviewGuideOrder = desired
        do { try persist("goal.reviews_reordered") } catch {
            state.goals?[index].reviewGuideOrder = goal.reviewGuideOrder
            throw error
        }
        return ["changed": true, "guide_ids": desired]
    }

    func reviewDiffTool(manager: Session, args: Object) async throws -> Object {
        let goal = try ownedGoal(string(args["goal_id"]), managerID: manager.id)
        let folder = string(args["worktree"]), baseName = string(args["base"])
        let after = max(0, args["after_unit"] as? Int ?? 0)
        // The lines of these files; otherwise the map of units.
        let named = (args["files"] as? [String])?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let wanted = named?.isEmpty == false ? named : nil
        let guides = goal.reviewGuides ?? []
        let loaded = try await Task.detached { () throws -> (repo: ReviewRepository, baseRef: String, base: String, head: String, branch: String?, diff: ReviewDiff, uncommitted: [String], files: [String: [String]]) in
            let repo = try ReviewRepository.open(folder)
            guard let head = repo.head() else { throw YmuxError.message("This checkout has no commits yet") }
            guard let baseRef = baseName.isEmpty ? repo.defaultBase() : baseName else { throw YmuxError.message("Couldn't find the remote's default branch; pass base (for example origin/main)") }
            let base = try repo.mergeBase(try repo.commit(baseRef), head)
            let diff = try repo.diff(base: base, head: head)
            let uncommitted = ((try? repo.uncommitted())?.files ?? []).map { ($0.untracked ? "untracked " : $0.status.rawValue + " ") + $0.path }
            // Repeated identical changes are matched by their surrounding lines.
            let latest = guides.first { $0.worktree == repo.path }?.latest
            let files = (try? repo.files(ReviewGuides.repeatedChangePaths(latest, diff).map { (head, $0) })) ?? [:]
            return (repo, baseRef, base, head, repo.branch(), diff, uncommitted, files)
        }.value
        let existing = goal.reviewGuides?.first { $0.worktree == loaded.repo.path }
        let assignment = existing?.latest.map { ReviewGuides.assign($0, to: loaded.diff, head: loaded.head, lines: { loaded.files[loaded.head + ":" + $0] }) }
        let chosen = wanted.map { names in loaded.diff.files.indices.filter { names.contains(loaded.diff.files[$0].path) || names.contains(loaded.diff.files[$0].displayPath) } }
        let listing = ReviewGuides.listing(loaded.diff, version: existing?.latest, assignment: assignment, after: after, showingLines: wanted != nil, files: chosen.map(Set.init))
        var result: Object = ["goal_id": goal.id, "worktree": loaded.repo.path, "base": loaded.base, "base_ref": loaded.baseRef, "head": loaded.head,
                              "branch": loaded.branch as Any? ?? NSNull(), "files": loaded.diff.files.count, "units": loaded.diff.units.count,
                              "added_lines": loaded.diff.addedCount, "removed_lines": loaded.diff.removedCount,
                              wanted == nil ? "unit_map" : "diff": listing.text, "next_unit": listing.next as Any? ?? NSNull()]
        if wanted == nil {
            result["read_diff"] = Self.readDiffCommand(worktree: loaded.repo.path, base: loaded.base, head: loaded.head)
            // A running Codex conversation keeps its old tool description, so the result explains itself.
            result["unit_map_note"] = "The map has no code. Run read_diff to read the changes (add -- <path> for one file). To split a unit across steps, call ymux_review_diff with files set to its paths for numbered lines."
        }
        if let wanted, let chosen {
            let known = Set(chosen.flatMap { [loaded.diff.files[$0].path, loaded.diff.files[$0].displayPath] })
            let unknown = wanted.filter { !known.contains($0) }
            if !unknown.isEmpty { result["unknown_files"] = unknown; result["unknown_files_note"] = "These aren't changed files in this diff; use the paths the unit map shows." }
        }
        if listing.next != nil { result["paging"] = "This page ends before U\(listing.next!). Call ymux_review_diff again with after_unit \(listing.next! - 1)" + (wanted == nil ? "" : " and the same files") + " for the rest; base and head stay the same unless the checkout changes." }
        if !loaded.uncommitted.isEmpty {
            result["uncommitted"] = Array(loaded.uncommitted.prefix(50))
            result["uncommitted_note"] = "These changes aren't committed, so they aren't in this diff; the reviewer sees them as unassigned. Commit them first, then call ymux_review_diff again."
        }
        if wanted == nil, let existing, let latest = existing.latest {
            var guide: Object = ["guide_id": existing.id, "version": latest.number, "head": latest.head,
                                 "steps": latest.steps.enumerated().map { ["number": $0.offset + 1, "title": $0.element.title] as Object }]
            // The review's name (#320): a version keeps it unless the lead sends a new one.
            guide["title"] = existing.title ?? NSNull()
            if existing.title == nil { guide["title_note"] = "This review has no title yet, so the user's sidebar names it after its first step. Pass title when you save." }
            if let assignment {
                guide["unassigned_units"] = assignment.unassigned.map { "U\($0)" }
                guide["note"] = latest.head == loaded.head
                    ? "The latest guide (version \(latest.number)) is for this head. Units are marked with their step."
                    : "The latest guide (version \(latest.number)) was written for head \(latest.head.prefix(10)). Units it still covers are marked [vN step k]; unassigned_units are new or changed since. To revise, pass revises \(latest.number) and continue steps with previous_step; to rewrite, omit revises."
            }
            if let pr = existing.pullRequest {
                guide["pull_request"] = pr.url
                guide["pull_request_note"] = "This is someone else's PR: review it, comment, and don't change its code. Base the guide on the PR's target branch (pass it as base)."
            }
            // The agent comments already on the guide (#195), so a new version doesn't repeat them.
            let agentComments = existing.comments.filter(\.isAgent)
            if !agentComments.isEmpty {
                guide["agent_comments"] = agentComments.suffix(100).map { comment -> Object in
                    var item: Object = ["comment_id": comment.id, "kind": comment.kind ?? "", "version": comment.version, "status": comment.dismissedAt != nil ? "dismissed" : comment.status.rawValue,
                                        "text": Self.quoted(comment.body.count > Self.anchorTextLimit ? String(comment.body.prefix(Self.anchorTextLimit)) + "…" : comment.body)]
                    if let anchor = comment.anchor, anchor.isText { item["on"] = "step_text"; item["lines"] = Self.lineRange(anchor) }
                    else if let anchor = comment.anchor { item["file"] = anchor.file; item["lines"] = Self.lineRange(anchor); if anchor.side == "old" { item["side"] = "removed" } }
                    if comment.adoptedAt != nil { item["adopted"] = true }
                    return item
                }
                guide["agent_comments_note"] = "Comments already on this guide" + (agentComments.count > 100 ? " (the latest 100 of \(agentComments.count))" : "") + ". They stay on the guide across versions: add only new ones in comments, and answer in a thread with ymux_reply_review_comment."
            }
            if let diagram = latest.diagram {
                guide["diagram"] = "Version \(latest.number) has a diagram (\(diagram.nodes.count) nodes). A revision keeps it, with links to the steps it continues, unless you pass diagram; pass {\"nodes\": []} to remove it."
            }
            result["latest_guide"] = guide
        }
        // The first guide for a checkout needs it; after that the lead asks if it lost it.
        if args["writing_guide"] as? Bool == true || (after == 0 && wanted == nil && existing?.latest == nil) { result["writing_guide"] = ReviewWritingGuide.text }
        else if wanted == nil, after == 0 { result["writing_guide_note"] = "The writing guide came with your first call for this checkout. If you no longer have it (after compaction or a handoff), call again with writing_guide: true." }
        result["next"] = "Write the guide with ymux_save_review_guide(goal_id, worktree, base, head, \(existing?.title == nil ? "title, " : "")summary, least_certain, not_verified, steps\(existing == nil ? "" : ", revises")), passing base and head exactly as given here."
        return result
    }

    /// Reads the same hunks ymux numbered, so its output lines up with the unit map.
    static func readDiffCommand(worktree: String, base: String, head: String) -> String {
        "git -C '" + worktree.replacingOccurrences(of: "'", with: "'\\''") + "' " + ReviewRepository.diffOptions.joined(separator: " ") + " \(base) \(head)"
    }

    func saveReviewGuideTool(manager: Session, args: Object, now: Date = Date()) async throws -> Object {
        let goalID = string(args["goal_id"])
        _ = try ownedGoal(goalID, managerID: manager.id)
        let folder = string(args["worktree"]), baseName = string(args["base"]), headName = string(args["head"])
        guard !baseName.isEmpty, !headName.isEmpty else { throw YmuxError.message("Pass base and head exactly as ymux_review_diff returned them") }
        let inputs = try ReviewStepInput.parse(args["steps"])
        let summary = string(args["summary"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let leastCertain = string(args["least_certain"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let notVerified = string(args["not_verified"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // The review's name (#320), optional: a conversation whose tool catalog predates it
        // can't send it, and a version without one keeps the guide's.
        if let value = args["title"], !(value is NSNull), !(value is String) { throw YmuxError.message("title must be a short text naming what the change does") }
        let titleText = (args["title"] as? String) ?? ""
        let title = ReviewGuide.normalizedName(titleText)
        if let value = args["revises"], !(value is Int) { throw YmuxError.message("revises must be the version number you are revising") }
        let revises = args["revises"] as? Int
        let diagram = ReviewDiagram.parse(args["diagram"], stepCount: inputs.count)
        // A step's own diagram (round 4), the same shape as the summary's.
        let stepDiagrams = ((args["steps"] as? [Object]) ?? []).map { ReviewDiagram.parse($0["diagram"], stepCount: inputs.count) }
        let diagramErrors = diagram.errors + stepDiagrams.enumerated().flatMap { index, parsed in parsed.errors.map { "Step \(index + 1): " + $0 } }
        // The lead's own comments, when it reviews someone else's PR (#195).
        let commentInput = ReviewCommentInput.parse(args["comments"])
        var pullRequest: ReviewPullRequest?
        if let value = args["pull_request"], !(value is NSNull), !((value as? String) ?? "x").isEmpty {
            guard let text = value as? String, let parsed = ReviewPullRequest.parse(text) else {
                throw YmuxError.message("pull_request must be the PR's link, such as https://github.com/owner/repo/pull/123")
            }
            pullRequest = parsed
        }
        let contextFiles = Set(inputs.flatMap { $0.context.map(\.file) }).union(commentInput.inputs.compactMap { $0.side == "new" ? $0.file : nil })
        let prRepository = pullRequest?.repository
        let loaded = try await Task.detached { () throws -> (repo: ReviewRepository, base: String, head: String, current: String?, branch: String?, diff: ReviewDiff, files: [String: [String]], uncommitted: Int, remote: String?, repository: String?) in
            let repo = try ReviewRepository.open(folder)
            let head = try repo.commit(headName)
            let base = try repo.mergeBase(try repo.commit(baseName), head)
            let diff = try repo.diff(base: base, head: head)
            // Context the agent quoted, and the changed files, whose lines around each unit are saved (F7).
            let changed = diff.files.filter { !$0.binary && $0.status != .deleted && $0.wholeReason == nil }.map(\.path)
            let files = try repo.files((Set(contextFiles).union(changed)).map { (head, $0) })
            let uncommitted = (try? repo.uncommitted())?.files.count ?? 0
            return (repo, base, head, repo.head(), repo.branch(), diff, files, uncommitted, prRepository.flatMap(repo.remote(for:)), repo.repositoryName())
        }.value
        // Read the goal again: it may have changed while git ran.
        let goal = try ownedGoal(goalID, managerID: manager.id)
        let existing = goal.reviewGuides?.first { $0.worktree == loaded.repo.path }
        if let revises {
            guard let latest = existing?.latest else { throw YmuxError.message("There is no guide for this checkout to revise; omit revises to write the first version") }
            guard latest.number == revises else { throw YmuxError.message("The latest guide for this checkout is version \(latest.number), not \(revises). Call ymux_review_diff and revise version \(latest.number).") }
        }
        let previous = revises == nil ? nil : existing?.latest
        let placed = ReviewGuides.placeComments(commentInput.inputs, stepCount: inputs.count, diff: loaded.diff, head: loaded.head, headLines: { loaded.files[loaded.head + ":" + $0] })
        let saved = try ReviewGuides.resolve(inputs, diff: loaded.diff, previous: previous, summary: summary, leastCertain: leastCertain, notVerified: notVerified,
                                             head: loaded.head, headLines: { loaded.files[loaded.head + ":" + $0] }, otherErrors: diagramErrors + commentInput.errors + placed.errors)
        // Pictures the explanations reference, copied into the goal's storage (round 4), and
        // since #417 those of the summary's three fields, within the same version limits.
        let summaryTexts = [("summary", summary), ("least_certain", leastCertain), ("not_verified", notVerified)]
        let mediaTexts = summaryTexts + saved.steps.enumerated().map { ("Step \($0.offset + 1)", $0.element.explanation) }, checkout = loaded.repo.path
        let mediaFolder = reviewMediaFolder(goalID)
        let media = await Task.detached { ReviewMedia.store(mediaTexts, checkout: checkout, folder: mediaFolder) }.value
        guard media.errors.isEmpty else {
            throw YmuxError.message("The guide wasn't saved:\n- " + media.errors.prefix(30).joined(separator: "\n- ") + "\nFix these and call ymux_save_review_guide again; nothing else changed.")
        }
        // Read the guide again after copying (R4-1): comments, resolutions and viewed
        // marks made meanwhile stay, and a version saved meanwhile makes this one stale.
        let current = try ownedGoal(goalID, managerID: manager.id).reviewGuides?.first { $0.worktree == loaded.repo.path }
        guard current?.latest?.number == existing?.latest?.number else {
            throw YmuxError.message("Version \(current?.latest?.number ?? 0) of this checkout's guide was saved while this one was being saved. Call ymux_review_diff and revise version \(current?.latest?.number ?? 0).")
        }
        var warnings = saved.warnings + media.warnings
        warnings += Self.uncopiedMediaWarnings(title: titleText, steps: saved.steps, args: args, comments: commentInput.inputs)
        if let current = loaded.current, current != loaded.head {
            warnings.append("head \(loaded.head.prefix(10)) isn't the checkout's HEAD (\(current.prefix(10))), so the reviewer's page says it is behind HEAD. Call ymux_review_diff and save a revision for HEAD.")
        }
        if title.count > ReviewGuide.nameAdvice {
            warnings.append("title has \(title.count) characters; the user's sidebar shows about \(ReviewGuide.nameAdvice). Name what the change does in a few words, and save a revision with a shorter one.")
        }
        let reviewsPR = pullRequest != nil || existing?.pullRequest != nil
        if loaded.uncommitted > 0 {
            warnings.append(reviewsPR
                ? "The checkout has \(loaded.uncommitted) file\(loaded.uncommitted == 1 ? "" : "s") with uncommitted changes; the reviewer sees them as unassigned. This is someone else's PR: don't change its code; restore those files so the checkout matches the PR."
                : "The checkout has \(loaded.uncommitted) file\(loaded.uncommitted == 1 ? "" : "s") with uncommitted changes; the reviewer sees them as unassigned. Commit them and save a revision.")
        }
        if var pr = pullRequest {
            pr.remote = loaded.remote
            pullRequest = pr
            if pr.remote == nil { warnings.append("No remote of this checkout is the repository of \(pr.url), so the page's Fetch can't read the PR's new commits. Add the remote (git remote add) and save again.") }
        }
        var version = ReviewGuideVersion(number: (current?.latest?.number ?? 0) + 1, base: loaded.base, baseRef: baseName == loaded.base ? nil : baseName, head: loaded.head, branch: loaded.branch,
                                         summary: summary, leastCertain: leastCertain, notVerified: notVerified, steps: saved.steps, warnings: warnings,
                                         authorID: manager.id, authorName: manager.title, revises: revises, createdAt: now)
        if version.baseRef == nil, let existingRef = current?.latest?.baseRef { version.baseRef = existingRef }
        version.summary = media.texts[0]; version.leastCertain = media.texts[1]; version.notVerified = media.texts[2]
        for (index, text) in media.texts.dropFirst(summaryTexts.count).enumerated() where index < version.steps.count { version.steps[index].explanation = text }
        for (index, parsed) in stepDiagrams.enumerated() where index < version.steps.count {
            switch parsed.parsed {
            case .diagram(let value, let steps): version.steps[index].diagram = value.linked(steps, to: saved.steps)
            case .removed: version.steps[index].diagram = nil
            // A continued step keeps its diagram unless it sends one.
            case .absent: version.steps[index].diagram = inputs[index].previousStep.flatMap { n in previous.flatMap { $0.steps.indices.contains(n - 1) ? $0.steps[n - 1].diagram : nil } }?.carried(to: saved.steps)
            }
        }
        switch diagram.parsed {
        case .diagram(let value, let steps): version.diagram = value.linked(steps, to: saved.steps)
        case .removed: version.diagram = nil
        // A revision that doesn't send one keeps the previous diagram.
        case .absent: version.diagram = previous?.diagram?.carried(to: saved.steps)
        }
        version.unitKeys = loaded.diff.units.map(\.key)
        version.unitContexts = ReviewGuides.occurrenceContexts(loaded.diff, lines: { loaded.files[loaded.head + ":" + $0] })
        let comments = ReviewGuides.agentComments(placed.placed, version: version, diff: loaded.diff, authorID: manager.id, authorName: manager.title, now: now)
        guard let g = state.goals?.firstIndex(where: { $0.id == goalID }) else { throw YmuxError.message("Unknown goal") }
        var guide = current ?? ReviewGuide(goalID: goalID, worktree: loaded.repo.path)
        if current == nil { guide.createdAt = now }
        guide.versions.append(version)
        guide.comments += comments
        // Compare content keys with the latest published version, even on a rewrite.
        // Rebasing can move both commits and reorder units without changing the work to review.
        // A new agent question (kind: question) also needs the reviewer even on the same diff.
        let previousRemoval = guide.removedAt
        if previousRemoval != nil, let latest = current?.latest,
           Set(latest.savedUnitKeys) != Set(version.savedUnitKeys) || comments.contains(where: { $0.kind == "question" }) {
            guide.removedAt = nil
        }
        let previousPR = guide.pullRequest
        if let pullRequest { guide.pullRequest = pullRequest }
        let previousTitle = guide.title
        if !title.isEmpty { guide.title = title }
        // The repository's name starts the review's name (#326).
        if let repository = loaded.repository { guide.repository = repository }
        // A step whose code the reviewer already viewed in the previous version stays viewed (#194).
        let marks = ReviewGuides.carriedMarks(guide.viewed, previous: current?.latest, new: version, diff: loaded.diff)
        for (id, mark) in marks { guide.viewed[id] = mark }
        guide.updateRequestedAt = nil; guide.updatedAt = now
        // A new version is unread on the review unless a client shows it (#309).
        let previousGoalUnseen = state.goals?[g].unseenReplyAt
        state.goals?[g].adoptGoalReviewUnseen()
        let previousUnseen = state.goals?[g].reviewGuides?.first { $0.id == guide.id }?.unseenAt
        guide.unseenAt = previousUnseen ?? (isReviewGuideViewed(guide.id) ? nil : now)
        if state.goals?[g].reviewGuides == nil { state.goals?[g].reviewGuides = [] }
        if let i = state.goals?[g].reviewGuides?.firstIndex(where: { $0.id == guide.id }) { state.goals?[g].reviewGuides?[i] = guide } else { state.goals?[g].reviewGuides?.append(guide) }
        state.goals?[g].refreshReviewUnseen()
        state.goals?[g].updatedAt = now
        // Saved off the main thread (#188 review F11); a failed save takes back only this version.
        do { try await persistDurably("review.guide_saved") } catch {
            let number = version.number, id = guide.id, created = current == nil
            if let p = reviewGuidePosition(id) {
                if created { state.goals?[p.goal].reviewGuides?.remove(at: p.guide) }
                else {
                    state.goals?[p.goal].reviewGuides?[p.guide].versions.removeAll { $0.number == number }
                    for (id, mark) in marks where state.goals?[p.goal].reviewGuides?[p.guide].viewed[id] == mark { state.goals?[p.goal].reviewGuides?[p.guide].viewed[id] = nil }
                    let ids = Set(comments.map(\.id))
                    state.goals?[p.goal].reviewGuides?[p.guide].comments.removeAll { ids.contains($0.id) }
                    if pullRequest != nil, state.goals?[p.goal].reviewGuides?[p.guide].pullRequest == pullRequest { state.goals?[p.goal].reviewGuides?[p.guide].pullRequest = previousPR }
                    if previousRemoval != nil, guide.removedAt == nil, state.goals?[p.goal].reviewGuides?[p.guide].removedAt == nil {
                        state.goals?[p.goal].reviewGuides?[p.guide].removedAt = previousRemoval
                    }
                    if !title.isEmpty, state.goals?[p.goal].reviewGuides?[p.guide].title == title { state.goals?[p.goal].reviewGuides?[p.guide].title = previousTitle }
                    state.goals?[p.goal].reviewGuides?[p.guide].unseenAt = previousUnseen
                }
                state.goals?[p.goal].unseenReplyAt = previousGoalUnseen
            }
            throw error
        }
        // The lead's conversation holds the comments it wrote; replies to them needn't repeat them.
        noteReviewSeen(sessionID: manager.id, ids: comments.map(\.id))
        return ["guide_id": guide.id, "version": version.number, "steps": version.steps.count, "warnings": warnings, "comments": comments.map(\.id),
                "pull_request": guide.pullRequest.map { $0.url as Any } ?? NSNull(),
                "diagram": version.diagram.map { "\($0.nodes.count) nodes, \($0.edges.count) edges" + (revises != nil && args["diagram"] == nil ? " (kept from version \(revises!))" : "") } ?? "none",
                "title": guide.title.map { $0 + (title.isEmpty && previousTitle != nil ? " (kept from an earlier version)" : "") } ?? "none: the user's sidebar names the review after its first step. Pass title on the next version.",
                "review_link": guide.link,
                "note": (warnings.isEmpty ? "Saved." : "Saved with warnings; fix them and save a revision, or explain in the guide why they don't apply.") +
                    (current == nil ? "" : " A done review returns to the sidebar if the new version changes the set of diff units or adds an agent question. A version with the same changes, for example after a rebase, otherwise leaves it done.") +
                    (goal.humanActions.contains { $0.contains(guide.link) }
                        ? " The goal's human action already links this guide and the link works for every version, so leave it as it is. The page offers this version to the user; mention it in the discussion only if they asked for it with a <review_update_request> or it holds new work beyond their comments."
                        : " Link the guide from the human action that asks the user to review the code, for example [guided review](\(guide.link)).")]
    }

    /// Fields whose pictures and videos ymux doesn't copy (#417): the review's title, step titles,
    /// revision notes, diagram labels and the lead's own comments. A reference there shows as
    /// text, so the save says so instead of leaving it for the reviewer to find.
    nonisolated static func uncopiedMediaWarnings(title: String, steps: [ReviewStep], args: Object, comments: [ReviewCommentInput]) -> [String] {
        var fields: [String] = []
        if ReviewMedia.hasReference(title) { fields.append("title") }
        for (index, step) in steps.enumerated() {
            if ReviewMedia.hasReference(step.title) { fields.append("step \(index + 1)'s title") }
            if ReviewMedia.hasReference(step.revisionNote ?? "") { fields.append("step \(index + 1)'s revision_note") }
        }
        func strings(_ value: Any?) -> [String] {
            if let text = value as? String { return [text] }
            if let list = value as? [Any] { return list.flatMap(strings) }
            if let object = value as? Object { return object.values.flatMap(strings) }
            return []
        }
        if strings(args["diagram"]).contains(where: ReviewMedia.hasReference) { fields.append("the diagram") }
        for (index, step) in ((args["steps"] as? [Object]) ?? []).enumerated() where strings(step["diagram"]).contains(where: ReviewMedia.hasReference) {
            fields.append("step \(index + 1)'s diagram")
        }
        for comment in comments where ReviewMedia.hasReference(comment.text) { fields.append("comment \(comment.position)") }
        guard !fields.isEmpty else { return [] }
        return ["A picture or video reference (![caption](path)) in " + fields.joined(separator: ", ") + " isn't copied: ymux copies media only in summary, least_certain, not_verified and step explanations, so the page shows this reference as text. Move it to one of those fields and save a revision."]
    }

    func replyReviewCommentTool(manager: Session, args: Object, now: Date = Date()) async throws -> Object {
        let commentID = string(args["comment_id"])
        let text = string(args["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Replies must contain 1–\(ReviewGuides.commentLimit) characters") }
        guard let position = reviewCommentPosition(commentID), let goal = state.goals?[position.goal], goal.managerID == manager.id else {
            throw YmuxError.message("Choose a review comment on a goal you lead")
        }
        if let id = manager.coordinatorGoalID, id != goal.id { throw YmuxError.message("Use only your assigned goal's review comments") }
        let worktree = goal.reviewGuides![position.guide].worktree, othersPR = goal.reviewGuides![position.guide].pullRequest != nil
        var commit: String?
        if let name = (args["commit"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            commit = try await Task.detached { try ReviewRepository.open(worktree).commit(name) }.value
        }
        guard let current = reviewCommentPosition(commentID) else { throw YmuxError.message("The comment is gone") }
        if let value = args["asks_user"], !(value is Bool) { throw YmuxError.message("asks_user must be true or false") }
        // Required for conversations whose tool list requires it (R23-8); a Codex
        // thread started before that has no asks_user and counts as false.
        if args["asks_user"] == nil, (manager.reviewToolRevision ?? 0) >= Self.asksUserToolRevision {
            throw YmuxError.message("asks_user is required: pass true when this reply asks the user something they must answer (a question, a choice between options, a confirmation), false otherwise. Nothing was posted; call ymux_reply_review_comment again with it.")
        }
        let asks = args["asks_user"] as? Bool == true
        let reply = ReviewReply(authorID: manager.id, authorName: manager.title, body: text, commit: commit, asksUser: asks ? true : nil, createdAt: now)
        state.goals?[current.goal].reviewGuides?[current.guide].comments[current.comment].replies.append(reply)
        state.goals?[current.goal].reviewGuides?[current.guide].updatedAt = now
        // Only a reply that needs the reviewer again takes back done (#370).
        let previousRemoval = state.goals?[current.goal].reviewGuides?[current.guide].removedAt
        if asks { state.goals?[current.goal].reviewGuides?[current.guide].removedAt = nil }
        // Unless a client already shows the review, the reply is unread on the review.
        // The goal's aggregate only includes listed reviews.
        let guideID = goal.reviewGuides![position.guide].id
        let previousGoalUnseen = state.goals?[current.goal].unseenReplyAt
        state.goals?[current.goal].adoptGoalReviewUnseen()
        let previousUnseen = state.goals?[current.goal].reviewGuides?[current.guide].unseenAt
        if previousUnseen == nil, !isReviewGuideViewed(guideID) {
            state.goals?[current.goal].reviewGuides?[current.guide].unseenAt = now
        }
        state.goals?[current.goal].refreshReviewUnseen()
        do { try await persistDurably("review.agent_replied") } catch {
            if let p = reviewCommentPosition(commentID) {
                state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].replies.removeAll { $0.id == reply.id }
                if asks, previousRemoval != nil, state.goals?[p.goal].reviewGuides?[p.guide].removedAt == nil {
                    state.goals?[p.goal].reviewGuides?[p.guide].removedAt = previousRemoval
                }
                state.goals?[p.goal].reviewGuides?[p.guide].unseenAt = previousUnseen
                state.goals?[p.goal].unseenReplyAt = previousGoalUnseen
            }
            throw error
        }
        // The lead's conversation holds what it wrote; a later reply needn't repeat it.
        noteReviewSeen(sessionID: manager.id, ids: [reply.id])
        return ["comment_id": commentID, "status": asks ? "asked" : "replied", "commit": commit as Any? ?? NSNull(),
                "note": asks ? "The question shows under the comment, marked as waiting for the user. It brings a done review back to the sidebar unless the review is hidden. Their answer comes back to you in this thread; keep the goal's request to review the guide as the human action, without a new action or a discussion post for it."
                    : "The reply shows under the comment and needs no discussion post. A done review stays done, with any unread mark on its row in the goal's Reviews tab. If you changed code, make sure it is committed and named in commit." + (!othersPR ? " When you have answered every comment and reply in this prompt, if you committed code for any of them, save one new guide version (ymux_review_diff, then ymux_save_review_guide with revises) for them all, not one per comment; the user's page keeps the version they are reading and offers the new one." : "")]
    }

    /// The whole thread of a review comment, for when the block in the prompt was cut.
    func readReviewCommentTool(manager: Session, args: Object) throws -> Object {
        let commentID = string(args["comment_id"])
        guard let position = reviewCommentPosition(commentID), let goal = state.goals?[position.goal], goal.managerID == manager.id,
              let guide = goal.reviewGuides?[position.guide] else { throw YmuxError.message("Choose a review comment on a goal you lead") }
        if let id = manager.coordinatorGoalID, id != goal.id { throw YmuxError.message("Use only your assigned goal's review comments") }
        let comment = guide.comments[position.comment], version = guide.version(comment.version) ?? guide.latest
        var result: Object = ["comment_id": comment.id, "guide": guide.id, "goal_id": goal.id, "worktree": guide.worktree, "version": comment.version, "status": comment.status.rawValue]
        let attachments = reviewAttachmentDirectory(goal.id)
        if let stepID = comment.stepID, let version, let number = version.stepNumber(stepID) { result["step"] = number; result["step_title"] = version.step(stepID)?.title ?? "" }
        if comment.isOnSummary { result["on"] = "summary" }
        if let anchor = comment.anchor, anchor.isText {
            result["on"] = "step_text"; result["lines"] = Self.lineRange(anchor); result["quoted_lines"] = anchor.lines
        } else if let anchor = comment.anchor {
            result["file"] = anchor.file; result["side"] = anchor.side == "old" ? "removed" : "new"; result["lines"] = anchor.start == anchor.end ? String(anchor.start) : "\(anchor.start)-\(anchor.end)"
            result["head"] = anchor.head; result["quoted_lines"] = anchor.lines
            if anchor.side != "old" { result["path"] = guide.worktree + "/" + anchor.file }
        }
        func entry(_ author: String, _ name: String?, _ body: String, commit: String?, asked: Bool, at date: Date) -> Object {
            var item: Object = ["author": author == "human" ? "user" : author == manager.id ? "you" : Self.quoted(name ?? "agent"),
                                "text": author == "human" ? "<user_text>\n" + Self.quoted(body) + "\n</user_text>" : Self.quoted(body),
                                "created_at": ISO8601DateFormatter().string(from: date)]
            if let commit { item["commit"] = commit }
            if asked { item["asked_user"] = true }
            if author == "human", let files = Self.attachmentObjects(body, directory: attachments) { item["attachments"] = files }
            return item
        }
        // The original comment always; then replies in order from `after`, as many
        // as fit in the page's budget (at least one), with a cursor for the rest (R23-7).
        if let value = args["after"], !(value is Int) { throw YmuxError.message("after must be the next_after number from the previous page") }
        let after = min(max(0, args["after"] as? Int ?? 0), comment.replies.count)
        result["comment"] = entry(comment.authorID, comment.authorName, comment.body, commit: nil, asked: false, at: comment.createdAt)
        var replies: [Object] = [], used = 0, index = after
        while index < comment.replies.count {
            let reply = comment.replies[index]
            let item = entry(reply.authorID, reply.authorName, reply.body, commit: reply.commit, asked: reply.asksUser == true, at: reply.createdAt)
            let size = string(item["text"]).utf8.count + 200
            if !replies.isEmpty, used + size > Self.readPageBytes { break }
            replies.append(item); used += size; index += 1
        }
        result["replies"] = replies
        result["reply_count"] = comment.replies.count
        result["first_reply"] = after
        result["has_more"] = index < comment.replies.count
        result["next_after"] = index < comment.replies.count ? index as Any : NSNull()
        noteReviewSeen(sessionID: manager.id, ids: [comment.id] + comment.replies[after..<index].map(\.id))
        return result
    }
    /// About this many bytes of replies per `ymux_read_review_comment` page.
    nonisolated static let readPageBytes = 24_000

    /// The comments the reviewer wants posted (#212): their own kept for later and
    /// the agent comments they adopted, with what posting them needs. ymux doesn't
    /// post them; the agent does, the way the user's setup does it.
    func commentsToPostTool(manager: Session, args: Object) throws -> Object {
        let goal = try readableGoal(string(args["goal_id"]), managerID: manager.id)
        if let value = args["include_posted"], !(value is Bool) { throw YmuxError.message("include_posted must be true or false") }
        let includePosted = args["include_posted"] as? Bool == true
        let folder = string(args["worktree"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let guides = goal.orderedReviewGuides.filter { folder.isEmpty || $0.worktree == folder || $0.worktree == (folder as NSString).standardizingPath }
        if !folder.isEmpty, guides.isEmpty { throw YmuxError.message("This goal has no guided review of \(folder)") }
        let iso = ISO8601DateFormatter(), attachments = reviewAttachmentDirectory(goal.id)
        var listed: [Object] = [], count = 0
        for guide in guides {
            let wanted = guide.comments.filter { $0.awaitsPosting || (includePosted && $0.postedAt != nil) }
            guard !wanted.isEmpty else { continue }
            var item: Object = ["guide_id": guide.id, "worktree": guide.worktree]
            if let latest = guide.latest { item["latest_version"] = latest.number; item["latest_head"] = latest.head; item["base"] = latest.base }
            if let pr = guide.pullRequest { item["pull_request"] = pr.url }
            item["comments"] = wanted.map { comment -> Object in
                // An adopted agent comment the user reworded (#285) posts the user's words.
                let byUser = !comment.isAgent || comment.postText != nil
                var entry: Object = ["comment_id": comment.id, "version": comment.version, "created_at": iso.string(from: comment.createdAt),
                                     "from": comment.isAgent ? (comment.authorID == manager.id ? "you" : Self.quoted(comment.authorName ?? "agent")) + (byUser ? ", adopted and reworded by the user" : ", adopted by the user") : "user",
                                     "text": byUser ? "<user_text>\n" + Self.quoted(comment.textToPost) + "\n</user_text>" : Self.quoted(comment.body)]
                if let kind = comment.kind { entry["kind"] = kind }
                if byUser, let files = Self.attachmentObjects(comment.textToPost, directory: attachments) { entry["attachments"] = files }
                if let stepID = comment.stepID, let version = guide.version(comment.version), let number = version.stepNumber(stepID) {
                    entry["step"] = number; entry["step_title"] = version.step(stepID)?.title ?? ""
                }
                if comment.isOnSummary { entry["on"] = "summary" }
                if let anchor = comment.anchor, anchor.isText {
                    // Lines of a content step's text (#417), such as the PR description: no file lines on GitHub.
                    entry["on"] = "step_text"; entry["start_line"] = anchor.start; entry["end_line"] = anchor.end; entry["quoted_lines"] = anchor.lines
                } else if let anchor = comment.anchor {
                    entry["file"] = anchor.file; entry["side"] = anchor.side == "old" ? "removed" : "new"
                    entry["start_line"] = anchor.start; entry["end_line"] = anchor.end; entry["commit"] = anchor.head; entry["quoted_lines"] = anchor.lines
                }
                if !comment.replies.isEmpty { entry["replies"] = comment.replies.count }
                if let posted = comment.postedAt { entry["posted_at"] = iso.string(from: posted); if let url = comment.postedURL { entry["posted_url"] = url } }
                return entry
            }
            listed.append(item); count += wanted.count
        }
        return ["goal_id": goal.id, "count": count, "guides": listed,
                "note": count == 0 ? "No comments are waiting to be posted. The user keeps a comment for later with the switch in the review page's comment box; adopted agent comments are listed too."
                    : "Post these the way the user asked (for example as one GitHub review on the pull request). file, side and start_line–end_line are lines at commit (side removed: old line numbers at the diff's base); if the branch moved since, find the quoted_lines again. A comment with step or on summary has no lines: post it in the review body or as a general comment. A comment with on step_text is on start_line–end_line of that step's text (its Markdown source, such as the PR description you pasted), quoted in quoted_lines: GitHub has no line comments there, so post it in the review body or as a general comment that quotes those lines. A comment with replies has a thread: read it with ymux_read_review_comment if it matters. Then call ymux_mark_review_comments_posted with the IDs you posted, so they aren't posted twice."]
    }

    /// Marks comments an agent posted (#212): they show as posted and resolved.
    func markCommentsPostedTool(manager: Session, args: Object, now: Date = Date()) async throws -> Object {
        guard let ids = args["comment_ids"] as? [String], !ids.isEmpty, ids.count <= 500 else { throw YmuxError.message("comment_ids must list 1–500 comment IDs from ymux_review_comments_to_post") }
        var url: String?
        if let value = args["url"], !(value is NSNull), !((value as? String) ?? "x").trimmingCharacters(in: .whitespaces).isEmpty {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), text.count <= 2048, LedgerMarkdown.linkURL(text)?.scheme?.hasPrefix("http") == true else {
                throw YmuxError.message("url must be an http(s) link to where they were posted, such as the GitHub review")
            }
            url = text
        }
        // Checked first: nothing is marked unless every ID can be.
        var positions: [(goal: Int, guide: Int, comment: Int)] = [], errors: [String] = []
        for id in Set(ids).sorted() {
            guard let position = reviewCommentPosition(id), let goal = state.goals?[position.goal], (try? readableGoal(goal.id, managerID: manager.id)) != nil else {
                errors.append("\(id): not a review comment on a goal you own or delegated"); continue
            }
            if let assigned = manager.coordinatorGoalID, assigned != goal.id { errors.append("\(id): not on your assigned goal"); continue }
            let comment = goal.reviewGuides![position.guide].comments[position.comment]
            if comment.postedAt != nil { continue }
            guard comment.awaitsPosting else { errors.append("\(id): not a comment the user kept to post or adopted"); continue }
            positions.append(position)
        }
        guard errors.isEmpty else { throw YmuxError.message("Nothing was marked. " + errors.joined(separator: "; ")) }
        var before: [String: ReviewComment] = [:]
        for p in positions {
            let comment = state.goals![p.goal].reviewGuides![p.guide].comments[p.comment]
            before[comment.id] = comment
            state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedAt = now
            state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedURL = url
            if comment.resolvedAt == nil { state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].resolvedAt = now }
            state.goals?[p.goal].reviewGuides?[p.guide].updatedAt = now
        }
        if !positions.isEmpty {
            // Saved before answering: an agent that's told they're marked won't post them again.
            do { try await persistDurably("review.comments_posted") } catch {
                for (id, comment) in before {
                    guard let p = reviewCommentPosition(id) else { continue }
                    state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedAt = comment.postedAt
                    state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedURL = comment.postedURL
                    state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].resolvedAt = comment.resolvedAt
                }
                throw error
            }
        }
        return ["marked": positions.count, "already_posted": Set(ids).count - positions.count,
                "note": "They show as posted on the review page, folded like resolved threads" + (url == nil ? "." : ", with the link.")]
    }

    // MARK: The reviewer's actions

    /// Posts a line or step comment and sends it to the goal's lead, with where
    /// its lines are in the checkout rather than the code (the lead reads them).
    /// `context` is the step's context excerpt the lines were commented in (#205), where the thread shows.
    /// With `keep`, the comment is saved for the reviewer to post later (#212) and nothing goes to the lead.
    @discardableResult
    public func postReviewComment(guideID: String, version: Int, stepID: String?, anchor: ReviewAnchor?, context: Int? = nil, text: String, keep: Bool = false, now: Date = Date()) async throws -> ReviewComment {
        try ensureGuideNotMoving(guideID)
        return try await postReviewComment(guideID: guideID, version: version, stepID: stepID, anchor: anchor, context: context, text: text, keep: keep, now: now, id: nil)
    }
    /// `id`: the comment's ID, a remote client's request ID (`review.comment`), so a resent request finds it.
    @discardableResult
    func postReviewComment(guideID: String, version: Int, stepID: String?, anchor: ReviewAnchor?, context: Int?, text: String, keep: Bool, now: Date, id: String?) async throws -> ReviewComment {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Comments must contain 1–\(ReviewGuides.commentLimit.formatted()) characters") }
        guard let worktree = reviewGuide(guideID)?.worktree else { throw YmuxError.message("This guide is no longer available") }
        let checkout = await Self.checkoutFacts(worktree: worktree, anchor: anchor)
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal], let guide = goal.reviewGuides?[position.guide] else {
            throw YmuxError.message("This guide is no longer available")
        }
        // The comment must fit the guide it's sent to (review R23-2): its version, and the step in it.
        guard let shown = guide.versions.first(where: { $0.number == version }) else { throw YmuxError.message("This guide has no version \(version)") }
        if let stepID, shown.step(stepID) == nil { throw YmuxError.message("That step isn't in version \(version) of this guide") }
        // Lines of a content step's text (#417): its Markdown source, as the reviewer read it.
        if let anchor, anchor.isText {
            guard context == nil, let stepID, let step = shown.step(stepID), step.isContent, anchor.start >= 1, anchor.end >= anchor.start,
                  anchor.end <= step.explanationLines.count, Array(step.explanationLines[(anchor.start - 1)..<anchor.end]) == anchor.lines else {
                throw YmuxError.message("Those lines aren't in the step's text")
            }
        }
        if let context {
            guard let stepID, let excerpt = shown.step(stepID)?.context, excerpt.indices.contains(context), let anchor, anchor.side == "new", excerpt[context].file == anchor.file else {
                throw YmuxError.message("That code isn't in the step's context excerpt")
            }
        }
        if !keep { try reviewLeadCheck(goal) }
        var comment = ReviewComment(version: shown.number, stepID: stepID, anchor: anchor, authorID: "human", body: text, createdAt: now)
        if let id { comment.id = id }
        comment.context = context
        if keep { comment.held = true }
        state.goals?[position.goal].reviewGuides?[position.guide].comments.append(comment)
        state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now
        if keep {
            do { try await persistDurably("review.comment_kept") } catch {
                if let p = reviewGuidePosition(guideID) { state.goals?[p.goal].reviewGuides?[p.guide].comments.removeAll { $0.id == comment.id } }
                throw error
            }
            return comment
        }
        try await sendReviewComment(goal: goal, guide: guide, version: shown, comment: comment, checkout: checkout, now: now) { guide in guide.comments.removeAll { $0.id == comment.id } }
        return comment
    }

    /// Sends a comment the reviewer had kept to post later (#212) to the lead after all.
    public func sendKeptReviewComment(guideID: String, commentID: String, now: Date = Date()) async throws {
        try ensureGuideNotMoving(guideID)
        guard let before = reviewGuide(guideID), let kept = before.comment(commentID) else { throw YmuxError.message("This comment is no longer available") }
        let checkout = await Self.checkoutFacts(worktree: before.worktree, anchor: kept.anchor)
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal], let guide = goal.reviewGuides?[position.guide],
              let c = guide.comments.firstIndex(where: { $0.id == commentID }) else { throw YmuxError.message("This comment is no longer available") }
        guard guide.comments[c].held == true, guide.comments[c].postedAt == nil else { throw YmuxError.message("This comment isn't one you kept to post later") }
        try reviewLeadCheck(goal)
        let previous = guide.comments[c]
        state.goals?[position.goal].reviewGuides?[position.guide].comments[c].held = nil
        state.goals?[position.goal].reviewGuides?[position.guide].comments[c].resolvedAt = nil
        let comment = state.goals![position.goal].reviewGuides![position.guide].comments[c]
        let version = guide.version(comment.version) ?? guide.latest!
        try await sendReviewComment(goal: goal, guide: guide, version: version, comment: comment, checkout: checkout, now: now) { guide in
            if let i = guide.comments.firstIndex(where: { $0.id == commentID }) { guide.comments[i].held = previous.held; guide.comments[i].resolvedAt = previous.resolvedAt }
        }
    }

    /// Queues a reviewer's new comment for the lead and saves it; `undo` takes the
    /// change to the guide back when the save fails.
    private func sendReviewComment(goal: Goal, guide: ReviewGuide, version: ReviewGuideVersion, comment: ReviewComment, checkout: (head: String?, file: ReviewWorkingFile), now: Date,
                                   undo: (inout ReviewGuide) -> Void) async throws {
        if let position = reviewGuidePosition(guide.id) { state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now }
        let location = Self.reviewLocation(worktree: guide.worktree, version: version, comment: comment, checkoutHead: checkout.head, file: checkout.file)
        let ref = ReviewFeedbackRef(guideID: guide.id, commentID: comment.id, location: location)
        let message = Self.reviewCommentMessage(guide: guide, version: version, comment: comment, reply: nil, location: location, recipient: goal.managerID,
                                                attachments: reviewAttachmentDirectory(goal.id)).text
        let sent = queueReviewMessage(goal, kind: "Review comment", text: message, review: ref, reason: Self.reviewReasons[0] + " (comment \(comment.id)).", now: now)
        do { try await persistDurably("review.comment_posted") } catch {
            undoReviewMessage(sent, previousGoal: goal, feedbackAt: now, guide: guide.id, undo)
            throw error
        }
        afterReviewMessage(goal, messageID: sent)
    }

    /// The reviewer's reply in a comment thread; it goes to the lead like a comment.
    public func replyToReviewComment(guideID: String, commentID: String, text: String, now: Date = Date()) async throws {
        try ensureGuideNotMoving(guideID)
        try await replyToReviewComment(guideID: guideID, commentID: commentID, text: text, now: now, id: nil)
    }
    /// `id`: the reply's ID, a remote client's request ID (`review.reply`).
    func replyToReviewComment(guideID: String, commentID: String, text: String, now: Date, id: String?) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Replies must contain 1–\(ReviewGuides.commentLimit.formatted()) characters") }
        guard let before = reviewGuide(guideID), let commented = before.comment(commentID) else { throw YmuxError.message("This comment is no longer available") }
        // For a lead whose conversation lacks the thread, the block recaps it with the comment's place.
        let checkout = await Self.checkoutFacts(worktree: before.worktree, anchor: commented.anchor)
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal], let guide = goal.reviewGuides?[position.guide],
              let c = guide.comments.firstIndex(where: { $0.id == commentID }) else { throw YmuxError.message("This comment is no longer available") }
        guard guide.comments[c].held != true else { throw YmuxError.message("This comment is kept to post later; send it to the agent first to discuss it") }
        try reviewLeadCheck(goal)
        var reply = ReviewReply(authorID: "human", body: text, createdAt: now)
        if let id { reply.id = id }
        let wasResolved = guide.comments[c].resolvedAt
        state.goals?[position.goal].reviewGuides?[position.guide].comments[c].replies.append(reply)
        state.goals?[position.goal].reviewGuides?[position.guide].comments[c].resolvedAt = nil
        state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now
        let comment = state.goals![position.goal].reviewGuides![position.guide].comments[c]
        let version = guide.version(comment.version) ?? guide.latest!
        let location = Self.reviewLocation(worktree: guide.worktree, version: version, comment: comment, checkoutHead: checkout.head, file: checkout.file)
        let ref = ReviewFeedbackRef(guideID: guide.id, commentID: commentID, replyID: reply.id, location: location)
        let sent = queueReviewMessage(goal, kind: "Review reply", text: Self.reviewCommentMessage(guide: guide, version: version, comment: comment, reply: reply, location: location, recipient: goal.managerID,
                                                                                                    attachments: reviewAttachmentDirectory(goal.id)).text,
                                      review: ref, reason: Self.reviewReasons[1] + " (comment \(commentID)).", now: now)
        do { try await persistDurably("review.comment_replied") } catch {
            undoReviewMessage(sent, previousGoal: goal, feedbackAt: now, guide: guideID) { guide in
                guard let i = guide.comments.firstIndex(where: { $0.id == commentID }) else { return }
                guide.comments[i].replies.removeAll { $0.id == reply.id }
                // Only if nothing has resolved the thread since.
                if guide.comments[i].resolvedAt == nil { guide.comments[i].resolvedAt = wasResolved }
            }
            throw error
        }
        afterReviewMessage(goal, messageID: sent)
    }

    public func setReviewCommentResolved(guideID: String, commentID: String, resolved: Bool, now: Date = Date()) throws {
        guard let position = reviewGuidePosition(guideID),
              let c = state.goals?[position.goal].reviewGuides?[position.guide].comments.firstIndex(where: { $0.id == commentID }) else { throw YmuxError.message("This comment is no longer available") }
        state.goals?[position.goal].reviewGuides?[position.guide].comments[c].resolvedAt = resolved ? now : nil
        // Reopening a dismissed agent comment takes the dismissal back too (#195).
        if !resolved { state.goals?[position.goal].reviewGuides?[position.guide].comments[c].dismissedAt = nil }
        state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now
        // Like other view state, saved off the main thread; a failure shows as an error (#188 review F11).
        persistInBackground(resolved ? "review.comment_resolved" : "review.comment_reopened")
    }

    /// The reviewer takes an agent's comment as their own, or takes that back (#195).
    /// Nothing is sent to the lead: it is the reviewer's own record.
    public func setReviewCommentAdopted(guideID: String, commentID: String, adopted: Bool, now: Date = Date()) throws {
        try changeAgentComment(guideID: guideID, commentID: commentID, now: now) { $0.adoptedAt = adopted ? ($0.adoptedAt ?? now) : nil }
        persistInBackground(adopted ? "review.comment_adopted" : "review.comment_unadopted")
    }

    /// The reviewer dismisses an agent's comment (#195): it is resolved and marked
    /// dismissed, and no longer adopted. Reopen takes the dismissal back.
    public func dismissReviewComment(guideID: String, commentID: String, now: Date = Date()) throws {
        try changeAgentComment(guideID: guideID, commentID: commentID, now: now) { $0.dismissedAt = now; $0.resolvedAt = now; $0.adoptedAt = nil }
        persistInBackground("review.comment_dismissed")
    }

    /// The reviewer changes the text of a comment waiting to be posted (#285): their own kept
    /// comment's text, or their wording for an agent comment they adopted (`postText`; the
    /// agent's message stays as it wrote it). Nothing goes to the lead. Saved before
    /// answering, as a kept comment is, so an agent listing comments to post reads the new text.
    public func editReviewComment(guideID: String, commentID: String, text: String, now: Date = Date()) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= ReviewGuides.commentLimit else { throw YmuxError.message("Comments must contain 1–\(ReviewGuides.commentLimit.formatted()) characters") }
        guard let position = reviewGuidePosition(guideID),
              let c = state.goals?[position.goal].reviewGuides?[position.guide].comments.firstIndex(where: { $0.id == commentID }) else { throw YmuxError.message("This comment is no longer available") }
        let previous = state.goals![position.goal].reviewGuides![position.guide].comments[c]
        guard previous.canEditForPosting else {
            throw YmuxError.message(previous.postedAt != nil ? "This comment was posted already; it stays as it went out"
                : previous.isAgent ? "Adopt the agent's comment to change what will be posted"
                : previous.held == true ? "Keep this comment to post again before editing it" : "A comment sent to the lead stays as it was sent; reply in its thread instead")
        }
        guard text != previous.textToPost else { return }
        var edited = previous
        if edited.isAgent { edited.postText = text == edited.body ? nil : text } else { edited.body = text }
        edited.editedAt = now
        state.goals?[position.goal].reviewGuides?[position.guide].comments[c] = edited
        state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now
        do { try await persistDurably("review.comment_edited") } catch {
            // Only if nothing has changed it since.
            if let p = reviewGuidePosition(guideID), let i = state.goals?[p.goal].reviewGuides?[p.guide].comments.firstIndex(where: { $0.id == commentID }),
               state.goals?[p.goal].reviewGuides?[p.guide].comments[i] == edited { state.goals?[p.goal].reviewGuides?[p.guide].comments[i] = previous }
            throw error
        }
    }

    /// Deletes the reviewer's own comment kept to post (#286). Only those: they never reached
    /// the lead and weren't posted. A comment sent to the lead is part of its conversation and
    /// a posted one is the record of what went out; an agent's comment is the lead's (Un-adopt
    /// takes it off the comments to post).
    public func deleteReviewComment(guideID: String, commentID: String, now: Date = Date()) throws {
        guard let position = reviewGuidePosition(guideID),
              let c = state.goals?[position.goal].reviewGuides?[position.guide].comments.firstIndex(where: { $0.id == commentID }) else { throw YmuxError.message("This comment is no longer available") }
        let comment = state.goals![position.goal].reviewGuides![position.guide].comments[c]
        guard comment.canDelete else {
            throw YmuxError.message(comment.isAgent ? "The agent's comments can't be deleted; Un-adopt takes one off the comments to post"
                : comment.postedAt != nil ? "This comment was posted already; it stays as the record of what went out" : "A comment sent to the lead can't be deleted; resolve it instead")
        }
        state.goals?[position.goal].reviewGuides?[position.guide].comments.remove(at: c)
        state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now
        persistInBackground("review.comment_deleted")
    }

    private func changeAgentComment(guideID: String, commentID: String, now: Date, _ change: (inout ReviewComment) -> Void) throws {
        guard let position = reviewGuidePosition(guideID),
              let c = state.goals?[position.goal].reviewGuides?[position.guide].comments.firstIndex(where: { $0.id == commentID }) else { throw YmuxError.message("This comment is no longer available") }
        guard state.goals![position.goal].reviewGuides![position.guide].comments[c].isAgent else { throw YmuxError.message("Only the agent's comments can be adopted or dismissed") }
        change(&state.goals![position.goal].reviewGuides![position.guide].comments[c])
        state.goals?[position.goal].reviewGuides?[position.guide].updatedAt = now
    }

    /// The reviewer chose the guide a goal's Review tab shows (#248). Only their view
    /// changes, so the goal's revision stays and agents see nothing new.
    public func showReviewGuide(_ guideID: String) {
        guard let position = reviewGuidePosition(guideID), state.goals?[position.goal].shownReviewGuideID != guideID else { return }
        state.goals?[position.goal].shownReviewGuideID = guideID
        saveUI()
    }

    /// The reviewer names a review (#320), or with nil resets it to the lead's title or the
    /// automatic name (`ReviewGuide.userTitle(for:)`). Their view, as done is: saved, outside the
    /// goal's revision, and not shown to agents.
    public var reviewRenameUnavailable: String? { nil }
    public func renameReviewGuide(_ guideID: String, to name: String?, now: Date = Date()) throws {
        guard let position = reviewGuidePosition(guideID), let guide = state.goals?[position.goal].reviewGuides?[position.guide] else { throw YmuxError.message("This guide is no longer available") }
        let userTitle = guide.userTitle(for: name)
        guard guide.userTitle != userTitle else { return }
        state.goals?[position.goal].reviewGuides?[position.guide].userTitle = userTitle
        saveUI()
    }

    /// Records the repository's name (#326) on guides saved before ymux kept it, so their names
    /// start with it too. Run once at launch (`startMaintenance`): one look per checkout, off the
    /// main thread; a checkout that's gone stays unnamed and its review keeps its old name.
    func recordReviewRepositories() async {
        let folders = Set((state.goals ?? []).flatMap { ($0.reviewGuides ?? []).filter { $0.repository == nil }.map(\.worktree) })
        guard !folders.isEmpty else { return }
        let names = await Task.detached { () -> [String: String] in
            var names: [String: String] = [:]
            for folder in folders {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue,
                      let name = (try? ReviewRepository.open(folder))?.repositoryName() else { continue }
                names[folder] = name
            }
            return names
        }.value
        guard !names.isEmpty else { return }
        var changed = false
        for g in (state.goals ?? []).indices {
            for i in (state.goals?[g].reviewGuides ?? []).indices {
                guard let guide = state.goals?[g].reviewGuides?[i], guide.repository == nil, let name = names[guide.worktree] else { continue }
                state.goals?[g].reviewGuides?[i].repository = name; changed = true
            }
        }
        if changed { saveUI() }
    }

    /// Marks a review done, which takes its item off the sidebar, or brings it back (#309; a
    /// guide "removed" from the Review tab's list in #248). Nothing else about it changes, and
    /// a goal can have none left. Marking it done clears the current unread mark.
    public func setReviewGuideRemoved(_ guideID: String, _ removed: Bool, now: Date = Date()) throws {
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal] else { throw YmuxError.message("This guide is no longer available") }
        guard (goal.reviewGuides?[position.guide].removedAt != nil) != removed else { return }
        state.goals?[position.goal].adoptGoalReviewUnseen()
        if removed { state.goals?[position.goal].reviewGuides?[position.guide].unseenAt = nil }
        state.goals?[position.goal].reviewGuides?[position.guide].removedAt = removed ? now : nil
        state.goals?[position.goal].refreshReviewUnseen()
        saveUI()
    }

    /// Hides a review from the sidebar, or shows it there again (#323). Unlike done, nothing
    /// brings it back but the reviewer: a new version or an agent reply leaves it hidden. Its
    /// unseen mark stays on the review, for the goal's Reviews tab, and leaves the goal's
    /// (`refreshReviewUnseen`) while hidden. Their view: saved, outside the goal's revision,
    /// and not shown to agents.
    public var reviewHideUnavailable: String? { nil }
    public func setReviewGuideHidden(_ guideID: String, _ hidden: Bool, now: Date = Date()) throws {
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal] else { throw YmuxError.message("This guide is no longer available") }
        guard (goal.reviewGuides?[position.guide].hiddenAt != nil) != hidden else { return }
        // A mark from before #309 is the goal's; put it on its reviews first, so hiding one
        // takes only that one's out of the goal's mark.
        state.goals?[position.goal].adoptGoalReviewUnseen()
        state.goals?[position.goal].reviewGuides?[position.guide].hiddenAt = hidden ? now : nil
        state.goals?[position.goal].refreshReviewUnseen()
        saveUI()
    }

    /// The user has looked at this review (#309): its agent replies and new version aren't
    /// unseen any more. Only their reading position changes, as for a goal's posts.
    public func markReviewGuideSeen(_ guideID: String) {
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal],
              let guide = goal.reviewGuides?[position.guide], goal.reviewUnseenAt(guide) != nil else { return }
        state.goals?[position.goal].adoptGoalReviewUnseen()
        state.goals?[position.goal].reviewGuides?[position.guide].unseenAt = nil
        state.goals?[position.goal].refreshReviewUnseen()
        saveUI()
    }

    /// Marks a step ("summary" for the summary) viewed at its current content
    /// fingerprint, or unviewed with nil.
    public func setReviewStepViewed(guideID: String, stepID: String, fingerprint: String?) throws {
        guard let position = reviewGuidePosition(guideID) else { throw YmuxError.message("This guide is no longer available") }
        guard state.goals?[position.goal].reviewGuides?[position.guide].viewed[stepID] != fingerprint else { return }
        state.goals?[position.goal].reviewGuides?[position.guide].viewed[stepID] = fingerprint
        persistInBackground("review.viewed")
    }

    /// Opens the current on-disk text, even when the guide is pinned to an earlier
    /// commit. Locate the clicked block's context when edits have shifted it.
    public func openReviewFile(guideID: String, path: String, line: Int? = nil, context: ReviewAnchor? = nil) async throws -> ReviewFileEdit {
        let (_, guide, _) = try reviewFileContext(guideID)
        let worktree = guide.worktree
        return try await Task.detached(priority: .userInitiated) {
            var edit = try ReviewFileEdit.read(guideID: guideID, worktree: worktree, path: path, line: line)
            if let line, let context, let relocated = Self.relocated(context, in: edit.text.components(separatedBy: "\n")) {
                edit.line = relocated.lowerBound + line - context.start
            }
            return edit
        }.value
    }

    public func openReviewFileRange(guideID: String, path: String, target: ReviewInlineEditTarget) async throws -> ReviewFileEdit {
        let (_, guide, _) = try reviewFileContext(guideID)
        return try await Task.detached(priority: .userInitiated) {
            try ReviewFileEdit.readRange(guideID: guideID, worktree: guide.worktree, path: path, lines: target.lines,
                                         line: target.line, expected: target.expected, padding: ReviewPage.contextLines)
        }.value
    }

    /// Saves the file, then sends the same kind of lead prompt as Update guide.
    /// A failed notification cannot undo a successful write to the working tree.
    public func saveReviewFile(_ edit: ReviewFileEdit, text: String, now: Date = Date()) async throws -> ReviewFileSaveResult {
        let (goal, guide, latest) = try reviewFileContext(edit.guideID)
        guard GoalMoveGit.realPath(guide.worktree) == edit.worktree else {
            throw YmuxError.message("The guide's checkout changed. Reopen the editor to continue.")
        }
        let result = try await Task.detached(priority: .userInitiated) { try edit.write(text) }.value
        switch result {
        case .unchanged: return .unchanged
        case .conflict(let current): return .conflict(current)
        case .rangeConflict: return .rangeConflict
        case .saved(let change):
            let current = reviewGuidePosition(edit.guideID)
            let recipient = current.flatMap { state.goals?[$0.goal] } ?? goal
            let currentGuide = current.flatMap { state.goals?[$0.goal].reviewGuides?[$0.guide] } ?? guide
            if let current { state.goals?[current.goal].reviewGuides?[current.guide].updateRequestedAt = now }
            let detail = """
                The user directly edited the checkout in guided review.
                File: \(String(reflecting: edit.path)). \(change.detail)
                Preserve the user's edits, include them in your next commit, and save a new guide version.
                """
            let prompt = Self.reviewUpdateMessage(guide: currentGuide, latest: currentGuide.latest ?? latest, detail: detail)
            let sent = queueReviewMessage(recipient, kind: "Review file edit", text: prompt, reason: Self.reviewReasons[3], now: now)
            var notificationError: String?
            do { try await persistDurably("review.file_edited") }
            catch { notificationError = error.localizedDescription }
            afterReviewMessage(recipient, messageID: sent)
            return .saved(notificationError: notificationError)
        }
    }

    private func reviewFileContext(_ guideID: String) throws -> (Goal, ReviewGuide, ReviewGuideVersion) {
        try ensureGuideNotMoving(guideID)
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal],
              let guide = goal.reviewGuides?[position.guide], let latest = guide.latest else {
            throw YmuxError.message("This guide is no longer available")
        }
        if let reason = ReviewFileEdit.unavailable(guide: guide) { throw YmuxError.message(reason) }
        try reviewLeadCheck(goal, action: "edit files")
        return (goal, guide, latest)
    }

    /// The banner's "Update guide" (#194).
    public func requestReviewGuideUpdate(guideID: String, detail: String, now: Date = Date()) async throws {
        try ensureGuideNotMoving(guideID)
        guard let position = reviewGuidePosition(guideID), let goal = state.goals?[position.goal], let guide = goal.reviewGuides?[position.guide], let latest = guide.latest else {
            throw YmuxError.message("This guide is no longer available")
        }
        try reviewLeadCheck(goal)
        let previous = guide.updateRequestedAt
        state.goals?[position.goal].reviewGuides?[position.guide].updateRequestedAt = now
        let text = Self.reviewUpdateMessage(guide: guide, latest: latest, detail: detail)
        let sent = queueReviewMessage(goal, kind: "Review update request", text: text, reason: Self.reviewReasons[2] + " of \(guide.worktree).", now: now)
        do { try await persistDurably("review.update_requested") } catch {
            // Only if no later request has replaced this one's time.
            undoReviewMessage(sent, previousGoal: goal, feedbackAt: now, guide: guideID) { if $0.updateRequestedAt == now { $0.updateRequestedAt = previous } }
            throw error
        }
        afterReviewMessage(goal, messageID: sent)
    }

    /// The tool revision this build gives conversations (named for the guided-review
    /// tools that introduced it): 2 made `asks_user` required on
    /// ymux_reply_review_comment (R23-8); 3 added the goal manager's scheduled-goal
    /// tools (#225); 4 added its remote host tools (#282); 5 added ymux_set_project_archived and
    /// ymux_list_projects' include_archived (#298); 6 added a remote host's leads'
    /// ymux_request_local_task (#313); 7 added ymux_cancel_local_task (#333); 8 added ymux_guide (#394); 9 added ymux_update_goal's
    /// action_choices (#400); 10 added ymux_list_triggers, ymux_propose_trigger and
    /// external_checks[].trigger.
    /// A Codex thread keeps the tools it started with.
    nonisolated static let reviewToolRevision = 10
    nonisolated static let asksUserToolRevision = 2, scheduledGoalToolRevision = 3, remoteHostToolRevision = 4, projectArchiveToolRevision = 5, localTaskToolRevision = 6, cancelLocalTaskToolRevision = 7, guideToolRevision = 8, actionChoicesToolRevision = 9, triggerToolRevision = 10

    /// The goal-review reasons of review feedback; a prompt that carries the
    /// feedback itself doesn't list them as other waiting work.
    nonisolated static let reviewReasons = ["The user commented on the guided review", "The user replied on the guided review", "The user asked you to update the guided review", "The user edited a file in the guided review"]

    private func reviewLeadCheck(_ goal: Goal, action: String = "comment") throws {
        guard goal.status != "done" else { throw YmuxError.message("This goal is done. Reopen it to \(action).") }
        guard goal.automaticOwner == true || state.sessions.contains(where: { $0.id == goal.managerID && $0.manager && !$0.archived }) else {
            throw YmuxError.message("This goal needs an active lead before you can \(action).")
        }
    }
    /// Queues a review message for delivery after the review action has been saved.
    private func queueReviewMessage(_ goal: Goal, kind: String, text: String, review: ReviewFeedbackRef? = nil, reason: String, now: Date) -> String {
        activateGoalForFeedback(goal.id, userFeedbackAt: now)
        var update = SupervisorUpdate(sourceID: "human", managerID: goal.managerID, kind: kind, detail: text)
        update.goalID = goal.id; update.createdAt = now; update.review = review
        if let i = state.goals?.firstIndex(where: { $0.id == goal.id }) { state.goals?[i].updatedAt = now }
        update.reviewEventID = queueGoalReview(goal.id, reason: reason)
        if state.supervisorUpdates == nil { state.supervisorUpdates = [] }
        state.supervisorUpdates?.append(update)
        savingReviewFeedback.insert(update.id)
        return update.id
    }
    /// After a failed save: takes back the message, and the change to that one
    /// guide (review R2: not the goal's other guides). The queued goal review
    /// stays; the lead finds nothing new in its inbox.
    private func undoReviewMessage(_ sent: String, previousGoal: Goal, feedbackAt: Date, guide id: String, _ change: (inout ReviewGuide) -> Void) {
        savingReviewFeedback.remove(sent)
        state.supervisorUpdates?.removeAll { $0.id == sent }
        if let i = state.goals?.firstIndex(where: { $0.id == previousGoal.id }),
           state.goals?[i].lastUserFeedbackAt == feedbackAt, previousGoal.lastUserFeedbackAt != feedbackAt {
            state.goals?[i].lastUserFeedbackAt = previousGoal.lastUserFeedbackAt
            if previousGoal.repairRequested { state.goals?[i].repairRequested = true }
        }
        guard let position = reviewGuidePosition(id) else { return }
        change(&state.goals![position.goal].reviewGuides![position.guide])
    }
    private func afterReviewMessage(_ goal: Goal, messageID: String) {
        savingReviewFeedback.remove(messageID)
        wakeInbox(state.supervisorUpdates?.first(where: { $0.id == messageID })?.managerID ?? goal.managerID)
        if goal.automaticOwner == true { scheduleGoalWork(goal.id) }
    }

    /// Bounds for a review block in the lead's prompt. A reply recaps at most
    /// `recapMessages` earlier messages the reader's conversation lacks (with the
    /// original comment), each cut at `threadMessageLimit`; the rest are a
    /// `ymux_read_review_comment` call away. A delta names its thread with the
    /// comment's first `anchorTextLimit` characters. Quoted removed lines, which
    /// the lead can't read in the checkout, stop at `commentedLineLimit` lines
    /// or `commentedCharacterLimit` characters.
    nonisolated static let recapMessages = 4
    nonisolated static let threadMessageLimit = 1500
    nonisolated static let anchorTextLimit = 120
    nonisolated static let commentedLineLimit = 20
    nonisolated static let commentedCharacterLimit = 2000
    nonisolated static let stepFileLimit = 20

    /// What the lead receives for a comment or the reviewer's reply in its
    /// thread: one `<review_comment>` or `<review_reply>` block, delivered in
    /// the lead's prompt or, failing that, its inbox. Only the text in
    /// `<user_text>` is the user's; the rest is ymux's context. A comment gives
    /// its place (`location`), not the code: the lead reads the lines itself.
    /// A reply carries only the thread messages missing from `seen` (those the
    /// reader's conversation holds): usually just the new message, named by the
    /// comment's place and opening words. When the conversation lacks the
    /// comment, it gets the place and a bounded recap. `recipient` is the reader,
    /// whose own earlier replies show as "You". `shown` is every thread message
    /// the block puts in front of the reader.
    nonisolated static func reviewCommentMessage(guide: ReviewGuide, version: ReviewGuideVersion, comment: ReviewComment, reply: ReviewReply?, location: String,
                                                 recipient: String? = nil, seen: Set<String> = [], attachments: URL? = nil) -> (text: String, shown: [String]) {
        let tag = reply == nil ? "review_comment" : "review_reply"
        let step = comment.stepID.flatMap { id in version.stepNumber(id).flatMap { n in version.step(id).map { (number: n, title: $0.title) } } }
        let known = reply != nil && seen.contains(comment.id)
        var attributes: [(String, String)] = [("comment_id", comment.id)]
        var parts: [String] = [], shown: [String] = [], attached: [String] = []
        if known {
            // The conversation has the comment: name the thread, nothing more.
            if let anchor = comment.anchor, anchor.isText {
                if let step { attributes.append(("step", String(step.number))) }
                attributes += [("on", "step_text"), ("lines", lineRange(anchor))]
            } else if let anchor = comment.anchor {
                attributes += [("file", anchor.file), ("lines", lineRange(anchor))]
                if anchor.side == "old" { attributes.append(("side", "removed")) }
            } else if let step { attributes += [("step", String(step.number)), ("step_title", step.title)] }
            else if comment.isOnSummary { attributes.append(("on", "summary")) }
            let opening = comment.body.count > anchorTextLimit ? String(comment.body.prefix(anchorTextLimit)) + "…" : comment.body
            attributes.append(("original_comment", opening))
        } else {
            attributes += [("guide", guide.id), ("worktree", guide.worktree), ("version", String(version.number)), ("head", String((comment.anchor?.head ?? version.head).prefix(10)))]
            // Someone else's PR (#195): the lead reviews and answers, and doesn't change its code.
            if let pr = guide.pullRequest { attributes.append(("pull_request", pr.url)) }
            if comment.isAgent, let kind = comment.kind { attributes.append(("your_comment_kind", kind)) }
            if let step { attributes += [("step", String(step.number)), ("step_title", step.title)] }
            if comment.isOnSummary { attributes.append(("on", "summary")) }
            if let anchor = comment.anchor, anchor.isText {
                attributes += [("on", "step_text"), ("lines", lineRange(anchor))]
            } else if let anchor = comment.anchor {
                attributes += [("file", anchor.file), ("lines", lineRange(anchor))]
                if anchor.side == "old" { attributes.append(("side", "removed")) }
            }
            if !location.isEmpty { parts.append(location) }
        }
        if let reply {
            // Earlier messages this conversation hasn't seen, oldest first: the comment, then the latest few replies.
            let unseen = comment.replies.prefix { $0.id != reply.id }.filter { !seen.contains($0.id) }
            let recent = unseen.suffix(recapMessages)
            var thread = known ? [] : [(comment.id, comment.authorID, comment.authorName, comment.body, false)]
            thread += recent.map { ($0.id, $0.authorID, $0.authorName, $0.body, $0.asksUser == true) }
            attached += thread.filter { $0.1 == "human" }.map(\.3)
            if !thread.isEmpty {
                var cut = false
                let messages = thread.map { item -> String in
                    let who = item.1 == "human" ? "User" : item.1 == recipient ? "You" : (item.2 ?? "Agent")
                    cut = cut || item.3.count > threadMessageLimit
                    return "\(who)\(item.4 ? " (asked the user)" : ""): " + (item.3.count > threadMessageLimit ? String(item.3.prefix(threadMessageLimit)) + "…" : item.3)
                }
                // Authors (agent titles) and messages are neutralized together.
                parts.append("<thread>\n" + quoted(messages.joined(separator: "\n---\n")) + "\n</thread>")
                shown += thread.map(\.0)
                let omitted = unseen.count - recent.count
                if omitted > 0 || cut {
                    parts.append((omitted > 0 ? "\(omitted) earlier message\(omitted == 1 ? "" : "s") in this thread \(omitted == 1 ? "isn't" : "aren't") shown" + (cut ? " and some are cut" : "") : "Some messages are cut")
                                 + "; read them with ymux_read_review_comment(comment_id), paging with after, if you need them.")
                }
            }
        }
        parts.append("<user_text>\n" + quoted(reply?.body ?? comment.body) + "\n</user_text>")
        if let note = attachmentNote(attached + [reply?.body ?? comment.body], directory: attachments) { parts.append(note) }
        shown.append(reply?.id ?? comment.id)
        return ("<\(tag) " + attributes.map { $0.0 + "=" + Self.tagAttribute($0.1) }.joined(separator: " ") + ">\n" + parts.joined(separator: "\n") + "\n</\(tag)>", shown)
    }
    /// Files the user pasted or attached (#256) are `assets/…` links in their
    /// text, relative to the goal's discussion folder; the lead gets each one's
    /// absolute path to read it with its own tools. nil when there are none.
    nonisolated static func attachmentNote(_ texts: [String], directory: URL?) -> String? {
        var seen = Set<String>()
        let files = texts.flatMap { LedgerMarkdown.attachmentPaths(in: $0, directory: directory) }.filter { seen.insert($0.target).inserted }
        guard !files.isEmpty else { return nil }
        return "Files the user attached, which you can read at these paths:\n" + files.map { "- " + quoted($0.target) + " is " + quoted($0.path) }.joined(separator: "\n")
    }
    /// The same files for a tool result: each `assets/…` target and its absolute path.
    nonisolated static func attachmentObjects(_ text: String, directory: URL?) -> [Object]? {
        let files = LedgerMarkdown.attachmentPaths(in: text, directory: directory)
        return files.isEmpty ? nil : files.map { ["target": $0.target, "path": $0.path] }
    }
    /// The goal's discussion folder, where the reviewer's pasted files are.
    func reviewAttachmentDirectory(_ goalID: String) -> URL? { goalLedgerURL(goalID)?.deletingLastPathComponent() }
    nonisolated static func lineRange(_ anchor: ReviewAnchor) -> String { anchor.start == anchor.end ? String(anchor.start) : "\(anchor.start)-\(anchor.end)" }

    /// Where a comment points, as one or two sentences of ymux's context: the
    /// file and lines in the checkout's working tree for the lead to read with
    /// its own tools, said differently when the checkout has moved since the
    /// comment was written. Removed lines, and lines the working tree no longer
    /// has, can't be read there, so those few lines are quoted. A step comment
    /// lists the step's files. `checkoutHead` and `file` describe the checkout
    /// when the comment or reply was sent (`checkoutFacts`).
    /// A command that prints a file at a commit, each argument quoted for the shell (R4-2):
    /// file names come from the repository and may hold any character, so it
    /// goes on a line of its own rather than in backticks.
    nonisolated static func gitShow(_ worktree: String, _ commit: String, _ file: String) -> String {
        quoted("git -C " + shellQuoted(worktree) + " show " + shellQuoted(commit + ":" + file))
    }
    nonisolated static func shellQuoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    nonisolated static func reviewLocation(worktree: String, version: ReviewGuideVersion, comment: ReviewComment, checkoutHead: String?, file: ReviewWorkingFile) -> String {
        func short(_ sha: String) -> String { String(sha.prefix(10)) }
        // Paths come from the repository: they can't form ymux's tags either.
        let tree = quoted(worktree)
        guard let anchor = comment.anchor else {
            var parts: [String] = []
            if comment.isOnSummary { parts.append("The comment is on the guide's summary of version \(version.number), so it's about the change as a whole, in \(tree).") }
            if let id = comment.stepID, let number = version.stepNumber(id), let step = version.step(id) {
                let files = stepFiles(step), listed = files.prefix(stepFileLimit)
                if !files.isEmpty {
                    parts.append("Step \(number) changes " + quoted(listed.joined(separator: ", ")) + (files.count > listed.count ? " and \(files.count - listed.count) more file\(files.count - listed.count == 1 ? "" : "s")" : "") + " in \(tree).")
                }
            }
            if let head = checkoutHead, head != version.head { parts.append("The checkout's HEAD has moved from \(short(version.head)), where this version of the guide was written, to \(short(head)).") }
            return parts.joined(separator: " ")
        }
        let range = anchor.start == anchor.end ? "line \(anchor.start)" : "lines \(anchor.start)-\(anchor.end)"
        if anchor.isText {
            // A content step's text (#417): lines of the Markdown the guide holds, not of a file.
            let step = comment.stepID.flatMap { id in version.stepNumber(id).map { "step \($0)" } } ?? "a step"
            return "The comment is on \(range) of \(step)'s text: the Markdown source of its explanation in guide version \(version.number), which isn't a file in the checkout. They are:\n" + commentedLines(anchor)
        }
        let name = quoted(anchor.file)
        if anchor.side == "old" {
            let base = short(version.base)
            return "The comment is on removed \(range) of \(name) as it was before the change (at the base, \(base)), so they aren't in the checkout. They were:\n"
                + commentedLines(anchor) + "\nThat file before the change, on a line of its own:\n" + gitShow(worktree, base, anchor.file)
        }
        let path = tree + "/" + name, at = short(anchor.head)
        let moved = checkoutHead.map { $0 != anchor.head } ?? false
        let since = moved ? "The checkout's HEAD has moved from \(at), where the comment was written, to \(short(checkoutHead!))" : "The working tree has changed since \(at), where the comment was written"
        let gone = "\nAt \(at) they were:\n" + commentedLines(anchor) + "\nThe file as it was, on a line of its own:\n" + gitShow(worktree, at, anchor.file)
        switch file {
        case .unknown:
            return "The comment is on \(range) of \(path) at \(at)" + (moved ? "; the checkout's HEAD is now \(short(checkoutHead!)), so they may have moved." : ".")
        case .missing:
            return since + ", and \(path) no longer exists." + gone
        case .lines(let lines):
            let count = anchor.lines.count
            if count > 0, anchor.start >= 1, anchor.end - anchor.start + 1 == count, anchor.end <= lines.count, lines[(anchor.start - 1)..<anchor.end].elementsEqual(anchor.lines) {
                return moved ? since + "; the commented lines are still \(range) of \(path)." : "Read the commented lines in the checkout: \(range) of \(path)."
            }
            if let found = relocated(anchor, in: lines) {
                let now = found.lowerBound == found.upperBound ? "line \(found.lowerBound)" : "lines \(found.lowerBound)-\(found.upperBound)"
                return since + "; the commented lines, \(lineRange(anchor)) at \(at), are now \(now) of \(path)."
            }
            return since + ", and \(path) no longer has the commented lines." + gone
        }
    }

    /// The anchor's lines where they are now: the exact run nearest the old
    /// place, or nil when they aren't there (or are only blank lines).
    nonisolated static func relocated(_ anchor: ReviewAnchor, in lines: [String]) -> ClosedRange<Int>? {
        let n = anchor.lines.count
        guard n > 0, n <= lines.count, anchor.lines.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        var best: Int?
        for i in 0...(lines.count - n) where lines[i] == anchor.lines[0] && lines[i..<(i + n)].elementsEqual(anchor.lines) {
            if best == nil || abs(i + 1 - anchor.start) < abs(best! + 1 - anchor.start) { best = i }
        }
        return best.map { ($0 + 1)...($0 + n) }
    }

    /// An anchor's own lines, numbered and bounded, for lines the checkout doesn't have.
    nonisolated static func commentedLines(_ anchor: ReviewAnchor) -> String {
        var shown: [String] = [], used = 0
        for (k, line) in anchor.lines.enumerated() {
            let code = line.hasSuffix("\r") ? String(line.dropLast()) : line
            let text = "\(anchor.start + k)  " + (code.count > 500 ? String(code.prefix(500)) + "…" : code)
            if k >= commentedLineLimit || (k > 0 && used + text.count > commentedCharacterLimit) { break }
            shown.append(text); used += text.count + 1
        }
        let left = anchor.lines.count - shown.count
        return "<commented_lines>\n" + quoted(shown.joined(separator: "\n")) + (left > 0 ? "\n… (\(left) more line\(left == 1 ? "" : "s"))" : "") + "\n</commented_lines>"
    }

    /// The files a step's units are in, in order (a unit key is `L:` or `F:`, the path, `:` and a hash).
    nonisolated static func stepFiles(_ step: ReviewStep) -> [String] {
        var files: [String] = []
        for ref in step.refs where ref.unit.count > 2 {
            let body = ref.unit.dropFirst(2)
            guard let colon = body.lastIndex(of: ":") else { continue }
            let path = String(body[..<colon])
            if !path.isEmpty, !files.contains(path) { files.append(path) }
        }
        return files
    }

    /// The checkout's HEAD and, for a comment on new lines, the commented file's
    /// working-tree lines, read off the main thread.
    nonisolated static func checkoutFacts(worktree: String, anchor: ReviewAnchor?) async -> (head: String?, file: ReviewWorkingFile) {
        await Task.detached { () -> (head: String?, file: ReviewWorkingFile) in
            guard let repo = try? ReviewRepository.open(worktree) else { return (nil, .unknown) }
            let head = repo.head()
            guard let anchor, anchor.side != "old", !anchor.file.isEmpty else { return (head, .unknown) }
            // As the page reads the checkout (R4-4): a regular file inside it, never through a
            // symlink, and no more than the size limit even if the file grows meanwhile.
            switch repo.entry(anchor.file) {
            case .file(let url, let size):
                guard size <= ReviewRepository.fileLimit, let handle = try? FileHandle(forReadingFrom: url) else { return (head, .unknown) }
                defer { try? handle.close() }
                guard let data = try? handle.read(upToCount: ReviewRepository.fileLimit + 1), data.count <= ReviewRepository.fileLimit, !data.contains(0) else { return (head, .unknown) }
                return (head, .lines(reviewLines(data)))
            case .missing:
                var info = stat()
                return (head, lstat(URL(fileURLWithPath: repo.path).appendingPathComponent(anchor.file).path, &info) == 0 ? .unknown : .missing)
            case .folder, .symlink: return (head, .unknown)
            }
        }.value
    }

    /// The block for a review message, written for `reader`, whose conversation
    /// holds the thread messages in `seen`; nil for an update request, an older
    /// message, or a comment that's gone (those use the saved text).
    func reviewBlock(_ update: SupervisorUpdate, reader: String?, seen: Set<String>) -> (text: String, shown: [String])? {
        guard let ref = update.review, let guide = reviewGuide(ref.guideID), let comment = guide.comment(ref.commentID), let version = guide.version(comment.version) else { return nil }
        var reply: ReviewReply?
        if let id = ref.replyID {
            guard let found = comment.replies.first(where: { $0.id == id }) else { return nil }
            reply = found
        }
        let goalID = reviewGuidePosition(guide.id).flatMap { state.goals?[$0.goal].id }
        return Self.reviewCommentMessage(guide: guide, version: version, comment: comment, reply: reply, location: ref.location, recipient: reader, seen: seen,
                                         attachments: goalID.flatMap(reviewAttachmentDirectory))
    }
    /// Blocks for review messages going to `reader` together, in order; each
    /// counts the messages earlier ones show as seen.
    func reviewBlocks(_ updates: [SupervisorUpdate], reader: Session) -> [String: (text: String, shown: [String])] {
        var seen = seenReviewMessages(reader), blocks: [String: (text: String, shown: [String])] = [:]
        for update in updates {
            guard let block = reviewBlock(update, reader: reader.id, seen: seen) else { continue }
            blocks[update.id] = block; seen.formUnion(block.shown)
        }
        return blocks
    }

    /// "Update guide": the guide and what changed since it was written.
    nonisolated static func reviewUpdateMessage(guide: ReviewGuide, latest: ReviewGuideVersion, detail: String) -> String {
        var attributes = [("guide", guide.id), ("worktree", guide.worktree), ("version", String(latest.number)), ("written_for_head", String(latest.head.prefix(10)))]
        if let pr = guide.pullRequest { attributes.append(("pull_request", pr.url)) }
        return "<review_update_request " + attributes.map { $0.0 + "=" + Self.tagAttribute($0.1) }.joined(separator: " ") + ">\n"
            + (detail.isEmpty ? "" : "<drift>\n" + quoted(detail) + "\n</drift>\n") + "</review_update_request>"
    }

    /// Text inside a review block can't open or close one of ymux's tags (R23-1).
    nonisolated static func quoted(_ text: String) -> String { PromptText.neutralized(text) }
}

/// A commented file in the checkout's working tree: its lines, gone, or not read
/// (too large, not a regular file, a removed-lines comment, or git failed).
public enum ReviewWorkingFile: Equatable, Sendable { case lines([String]), missing, unknown }

extension ReviewGuides {
    /// The unit listing `ymux_review_diff` returns, from unit `after + 1`, cut at
    /// about `limit` characters; `next` is the first unit not listed. Without
    /// `showingLines` it is only the map: each unit's place and size.
    public static func listing(_ diff: ReviewDiff, version: ReviewGuideVersion?, assignment: Assignment?, after: Int = 0, limit: Int = 40000, showingLines: Bool = true, files: Set<Int>? = nil) -> (text: String, next: Int?) {
        var text = "", lastFile = -1
        for unit in diff.units where unit.number > after && files?.contains(unit.file) != false {
            var block = ""
            let file = diff.files[unit.file]
            if unit.file != lastFile {
                var notes = [file.status.rawValue, "+\(file.addedCount) −\(file.removedCount)"]
                if file.modeChanged, let old = file.oldMode, let new = file.newMode { notes.append("mode \(old) → \(new)") }
                if file.untracked { notes.append("untracked") }
                block += "\n### \(file.displayPath) (\(notes.joined(separator: ", ")))" + (file.wholeReason.map { " — one unit: \($0)" } ?? "") + "\n"
            }
            var tag = ""
            if let version, let owners = assignment?.owners[unit.number] {
                tag = "  [v\(version.number) " + owners.map { owner in "step \(owner.step + 1)" + (owner.range.map { " lines \($0.lowerBound)-\($0.upperBound)" } ?? "") }.joined(separator: ", ") + "]"
            } else if version != nil { tag = "  [unassigned]" }
            if unit.isWhole {
                block += "\(unit.label)  whole file\(unit.lineCount > 0 ? " (\(unit.lineCount) changed lines)" : "")\(tag)\n"
                if showingLines, unit.lineCount > 0, unit.lineCount <= 60 {
                    for (k, line) in diff.lines(of: unit).enumerated() { block += Self.listedLine(k + 1, line) }
                } else if showingLines, unit.lineCount > 60 { block += "     (content omitted; assign it whole as \(unit.label))\n" }
            } else {
                let hunk = file.hunks[unit.hunk!]
                let where_ = [hunk.oldCount > 0 ? "-\(hunk.oldStart),\(hunk.oldCount)" : nil, hunk.newCount > 0 ? "+\(hunk.newStart),\(hunk.newCount)" : nil].compactMap { $0 }.joined(separator: " ")
                block += "\(unit.label)  \(where_)\(showingLines ? "" : "  (\(unit.lineCount) line\(unit.lineCount == 1 ? "" : "s"))")\(tag)\n"
                if showingLines { for (k, line) in diff.lines(of: unit).enumerated() { block += Self.listedLine(k + 1, line) } }
            }
            if !text.isEmpty, text.count + block.count > limit { return (text, unit.number) }
            text += block; lastFile = unit.file
        }
        return (text.isEmpty ? (files == nil ? "(no committed changes)" : "(none of these files has changes)") : text, nil)
    }
    private static func listedLine(_ n: Int, _ line: (removed: Bool, text: String)) -> String {
        let text = line.text.count > 240 ? String(line.text.prefix(240)) + "…" : line.text
        return String(repeating: " ", count: max(1, 5 - String(n).count)) + "\(n) " + (line.removed ? "-" : "+") + " " + text + "\n"
    }
}

extension WorkspaceView {
    public func reviewGuide(_ id: String) -> ReviewGuide? {
        for goal in state.goals ?? [] { if let guide = goal.reviewGuides?.first(where: { $0.id == id }) { return guide } }
        return nil
    }
}
