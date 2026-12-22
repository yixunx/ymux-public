import Foundation

/// User replies delivered in the lead's prompt (#149). A reply used to arrive as
/// a reconciliation trigger naming only the goal, so the lead read the goal, its
/// inbox and the discussion before it could answer. The prompt now carries the
/// reply itself, the goal's revision and what the lead hasn't seen of the
/// discussion; delivery acknowledges the inbox messages. Other pending work (agent
/// messages, subgoal or check events) no longer holds the reply back (#168): the
/// prompt names it and leaves the revision to the inbox read, so an update can't
/// consume events the lead wasn't shown. An uncertain send keeps the
/// reconciliation path. What the lead's conversation has seen of its goal is
/// saved on the session (`seenDiscussion`) and survives a restart (#155); it is
/// forgotten on compaction, rollback, or a new conversation.
@MainActor extension Coordinator {
    /// Larger replies keep the inbox path rather than one very long prompt.
    nonisolated static let directReplyLimit = 24000
    /// Unseen earlier entries are included when there are at most this many and they're short.
    nonisolated static let directReplyGapEntries = 5
    nonisolated static let directReplyGapCharacters = 6000

    /// Review blocks (#188 round 3) go along up to this many characters; later ones stay in the inbox.
    nonisolated static let directReviewLimit = 48000
    /// The newest this many review thread messages a conversation holds are remembered; an older one counts as unseen and is recapped.
    nonisolated static let seenReviewLimit = 1000

    /// Goal-review reasons for feedback a direct prompt carries itself.
    nonisolated static func isUserReplyReview(_ reason: String) -> Bool {
        reason == "User message addressed directly to this goal" || reason.hasPrefix("The user replied to a human action") || reason.hasPrefix("User reports completing: ")
            || reviewReasons.contains { reason.hasPrefix($0) }
    }
    /// Review feedback saved as a block the prompt can carry (older messages keep the inbox path).
    nonisolated static func isInlineReview(_ update: SupervisorUpdate) -> Bool {
        update.isReviewFeedback && update.detail.hasPrefix("<review_")
    }

    /// The entries of its own goal's discussion that `threadID` holds, or nil when unknown.
    func seenLedgerEntries(sessionID: String, threadID: String, goalID: String) -> (ids: Set<String>, notifiedGap: String?)? {
        guard let seen = state.sessions.first(where: { $0.id == sessionID })?.seenDiscussion,
              seen.threadID == threadID, seen.goalID == goalID else { return nil }
        var ids = Set(seen.also ?? [])
        let entries = goalLedger(goalID)
        if let through = seen.through, let end = entries.firstIndex(where: { $0.id == through }) { ids.formUnion(entries[...end].map(\.id)) }
        return (ids, seen.notifiedGap)
    }
    /// Only a lead's own goal is recorded: that is the only discussion delivered in its prompt.
    func noteLedgerSeen(sessionID: String, goalID: String, ids: [String], notifiedGap: String? = nil) {
        guard !ids.isEmpty, let i = state.sessions.firstIndex(where: { $0.id == sessionID }),
              state.sessions[i].coordinatorGoalID == goalID, case let thread = state.sessions[i].threadID, !thread.isEmpty else { return }
        let previous = seenLedgerEntries(sessionID: sessionID, threadID: thread, goalID: goalID)
        let seen = (previous?.ids ?? []).union(ids)
        let entries = goalLedger(goalID)
        let held = entries.prefix { seen.contains($0.id) }.count
        let also = entries[held...].map(\.id).filter(seen.contains)
        let record = SeenDiscussion(threadID: thread, goalID: goalID, through: held > 0 ? entries[held - 1].id : nil, also: also.isEmpty ? nil : also, notifiedGap: notifiedGap ?? previous?.notifiedGap)
        if state.sessions[i].seenDiscussion != record { state.sessions[i].seenDiscussion = record }
    }
    /// The review thread messages `session`'s current conversation holds.
    func seenReviewMessages(_ session: Session) -> Set<String> {
        guard let seen = session.seenReview, !session.threadID.isEmpty, seen.threadID == session.threadID else { return [] }
        return Set(seen.messages)
    }
    /// Review thread messages a prompt or tool result put in front of the session's
    /// conversation, or that it wrote.
    func noteReviewSeen(sessionID: String, ids: [String]) {
        guard !ids.isEmpty, let i = state.sessions.firstIndex(where: { $0.id == sessionID }), case let thread = state.sessions[i].threadID, !thread.isEmpty else { return }
        var messages = state.sessions[i].seenReview?.threadID == thread ? state.sessions[i].seenReview!.messages : []
        var have = Set(messages)
        for id in ids where have.insert(id).inserted { messages.append(id) }
        if messages.count > Self.seenReviewLimit { messages.removeFirst(messages.count - Self.seenReviewLimit) }
        let record = SeenReview(threadID: thread, messages: messages)
        if state.sessions[i].seenReview != record { state.sessions[i].seenReview = record }
    }

    /// Records the discussion entries a tool result put in front of the lead. Besides
    /// ledger pages, an inbox read carries the user's replies and a goal read its
    /// description; without these, entries the lead already had stayed "new to
    /// you" in every later prompt (#167).
    func noteLedgerRead(_ name: String, value: Any, session: Session) {
        guard let result = value as? Object else { return }
        if ["ymux_read_inbox", "ymux_wait_for_updates"].contains(name) {
            let shown = Set((result["messages"] as? [Object] ?? []).map { string($0["id"]) })
            // Review feedback a read returned has reached its reader; a later prompt doesn't carry it again (R23-4).
            for i in (state.supervisorUpdates ?? []).indices where shown.contains(state.supervisorUpdates![i].id) && state.supervisorUpdates![i].isReviewFeedback && state.supervisorUpdates![i].delivery == "pending" {
                state.supervisorUpdates?[i].delivery = "delivered"
            }
            // The thread messages those blocks showed, as `inboxResult` recorded them when it
            // wrote them: a compaction between a wait's wake-up and here can't change them (R4-5).
            let recorded = result[Self.reviewShownKey] as? [String: [String]] ?? [:]
            noteReviewSeen(sessionID: session.id, ids: (result["messages"] as? [Object] ?? []).flatMap { recorded[string($0["id"])] ?? [] })
        }
        guard let goalID = session.coordinatorGoalID else { return }
        switch name {
        case "ymux_read_goal_ledger":
            guard let entries = result["entries"] as? [Object] else { return }
            noteLedgerSeen(sessionID: session.id, goalID: string(result["goal_id"]), ids: entries.map { string($0["id"]) })
        case "ymux_read_inbox", "ymux_wait_for_updates":
            let shown = Set((result["messages"] as? [Object] ?? []).map { string($0["id"]) })
            let ids = (state.supervisorUpdates ?? []).filter { shown.contains($0.id) && $0.goalID == goalID }.compactMap(\.ledgerEntryID)
            noteLedgerSeen(sessionID: session.id, goalID: goalID, ids: ids)
        case "ymux_read_goal":
            guard string(result["id"]) == goalID, result["detail"] != nil else { return }
            noteLedgerSeen(sessionID: session.id, goalID: goalID, ids: goalLedger(goalID).filter { $0.kind == "description" }.map(\.id))
        default: break
        }
    }

    /// The user feedback a direct delivery would carry, or nil when there is none or
    /// another send is under way. Other pending work goes along (#168).
    /// Guided-review comments, thread replies and update requests come too (#188
    /// round 3), in order, up to `directReviewLimit`.
    func directReplyMessages(_ goal: Goal, owner: Session, includeReviews: Bool = true) -> [SupervisorUpdate]? {
        guard owner.coordinatorGoalID == goal.id, goal.coordinatorGeneration != nil, !owner.threadID.isEmpty,
              !(goal.reviewEvents ?? []).contains(where: { $0.delivery == "sending" }) else { return nil }
        let feedback = (state.supervisorUpdates ?? []).filter { $0.managerID == owner.id && $0.goalID == goal.id && $0.isUserOrigin }
        let pending = feedback.filter { $0.delivery == "pending" && !savingReviewFeedback.contains($0.id) }
        guard !pending.isEmpty, !feedback.contains(where: { $0.delivery == "sending" }),
              pending.filter(\.isHumanFeedback).allSatisfy({ $0.ledgerEntryID != nil }) else { return nil }
        // Sized as this lead's conversation would get them: a reply it has the thread for is small.
        var budget = Self.directReviewLimit, reviews: Set<String> = [], seen = seenReviewMessages(owner)
        for message in pending where includeReviews && Self.isInlineReview(message) {
            let block = reviewBlock(message, reader: owner.id, seen: seen)
            let size = block?.text.count ?? message.detail.count
            guard size <= budget || reviews.isEmpty else { break }
            budget -= size; reviews.insert(message.id)
            if let block { seen.formUnion(block.shown) }
        }
        let carried = pending.filter { $0.isHumanFeedback || reviews.contains($0.id) }
        return carried.isEmpty ? nil : carried
    }

    /// Review feedback for the goal that a prompt can carry but hasn't yet.
    func reviewOverflow(_ goal: Goal, manager: String, excluding carried: Set<String> = []) -> [SupervisorUpdate] {
        (state.supervisorUpdates ?? []).filter { $0.managerID == manager && $0.goalID == goal.id && Self.isInlineReview($0) && $0.delivery == "pending" && !savingReviewFeedback.contains($0.id) && !carried.contains($0.id) }
    }
    func hasReviewOverflow(_ goal: Goal, manager: String) -> Bool { !reviewOverflow(goal, manager: manager).isEmpty }
    /// Says that review feedback which didn't fit comes in the next prompt (R23-4).
    func overflowNote(_ goal: Goal, owner: Session, messages: [SupervisorUpdate]) -> String? {
        let left = reviewOverflow(goal, manager: owner.id, excluding: Set(messages.map(\.id))).count
        guard left > 0, messages.contains(where: Self.isInlineReview) else { return nil }
        return "\(left) more guided-review item\(left == 1 ? "" : "s") didn't fit in this prompt; \(left == 1 ? "it comes" : "they come") in your next one."
    }

    /// What else waits for the lead besides `messages`: unacknowledged inbox
    /// messages and its goal's unconsumed events other than user replies.
    /// Review feedback that comes in the next prompt isn't counted (`overflowNote`).
    func otherPendingWork(_ goal: Goal, owner: Session, messages: [SupervisorUpdate]) -> String? {
        let delivered = Set(messages.map(\.id))
        let next = messages.contains(where: Self.isInlineReview) ? Set(reviewOverflow(goal, manager: owner.id).map(\.id)) : []
        let inbox = (state.supervisorUpdates ?? []).filter { $0.managerID == owner.id && !delivered.contains($0.id) && !next.contains($0.id) }
        let events = (goal.reviewEvents ?? []).filter { $0.delivery != "consumed" && !Self.isUserReplyReview($0.reason) }.suffix(10)
        guard !inbox.isEmpty || !events.isEmpty else { return nil }
        var parts: [String] = []
        if !inbox.isEmpty {
            var senders: [String] = []
            for update in inbox {
                let name = update.isHumanFeedback || update.sourceID == "human" ? "you" : state.sessions.first { $0.id == update.sourceID }?.title ?? "ymux"
                if !senders.contains(name) { senders.append(name) }
            }
            parts.append("\(inbox.count) unacknowledged inbox message\(inbox.count == 1 ? "" : "s") (from " + senders.prefix(5).joined(separator: ", ") + (senders.count > 5 ? ", …" : "") + ")")
        }
        if !events.isEmpty { parts.append("goal events: " + events.map { Self.tagAttribute(String($0.reason.prefix(200))) }.joined(separator: "; ")) }
        return "Also waiting for you: " + parts.joined(separator: " and ") + ". Read them with ymux_read_inbox before you update the goal, and pass the revision that read gives as expected_revision."
    }

    /// The prompt for a direct delivery, the discussion entries and the review
    /// thread messages it puts in front of the lead.
    func directReplyPrompt(_ goal: Goal, owner: Session, messages: [SupervisorUpdate], running: Bool) -> (text: String, carried: CarriedReplies)? {
        let entries = goalLedger(goal.id)
        let discussion = messages.filter(\.isHumanFeedback), reviews = messages.filter(Self.isInlineReview)
        let replies = discussion.compactMap { message in entries.first { $0.id == message.ledgerEntryID } }
        guard replies.count == discussion.count, discussion.count + reviews.count == messages.count, !messages.isEmpty,
              replies.reduce(0, { $0 + $1.body.count }) <= Self.directReplyLimit else { return nil }
        // Standing rules (acknowledged, revision, how to answer) are in the goal-review
        // instructions; the prompt carries only this delivery's facts, with the user's
        // text in tags so it can't be mistaken for ymux's (#151).
        // With other work pending, the revision comes from the inbox read that shows it.
        let other = otherPendingWork(goal, owner: owner, messages: messages)
        let what = [replies.isEmpty ? nil : "replied in the discussion", reviews.isEmpty ? nil : "left feedback on a guided review"].compactMap { $0 }.joined(separator: " and ")
        // Titles, replies and entries are anyone's text: they can't form ymux's tags (R23-1).
        var lines = ["The user \(what) of goal \"\(PromptText.neutralized(goal.title))\" (goal_id \(goal.id)" + (other == nil ? ", revision \(goal.revision))" : ")") + (running ? " while you're working:" : ":")]
        // Review feedback, each block written for what this conversation has seen of its thread.
        let blocks = reviewBlocks(reviews, reader: owner)
        lines += reviews.map { blocks[$0.id]?.text ?? $0.detail }
        var carried = CarriedReplies(goalID: goal.id, messageIDs: messages.map(\.id), entryIDs: [],
                                     reviewIDs: reviews.flatMap { blocks[$0.id]?.shown ?? [] })
        let overflow = overflowNote(goal, owner: owner, messages: messages)
        let guide = guideReminder([goal], reader: owner.id, reviews: reviews.contains(where: Self.needsReviewGuide))
        guard let first = replies.first, let firstIndex = entries.firstIndex(where: { $0.id == first.id }) else {
            // Answering code comments needs no discussion context.
            if let other { lines.append(other) }
            if let overflow { lines.append(overflow) }
            if let guide { lines.append(guide) }
            return (lines.joined(separator: "\n\n"), carried)
        }
        for reply in replies {
            var attributes = "entry_id=\"\(reply.id)\""
            if let action = reply.quotedAction { attributes += (reply.kind == "completion" ? " marks_done=" : " request=") + Self.tagAttribute(action) }
            lines.append(reply.kind == "completion" ? "<user_reply \(attributes) />" : "<user_reply \(attributes)>\n" + PromptText.neutralized(reply.body) + "\n</user_reply>")
        }
        // A permission that ymux already sent to a worker (#477): the lead has nothing to pass on.
        for id in replies.compactMap(\.sentToSessionID) where id != owner.id {
            lines.append(Self.allowedCallNote(id, agent: state.sessions.first { $0.id == id }.map { PromptText.neutralized(view.agentName($0)) } ?? "the worker"))
        }
        // The replies' `assets/…` links are relative to the discussion folder: the lead gets
        // each file's absolute path, as for review comments (#325).
        let assets = reviewAttachmentDirectory(goal.id)
        if let note = Self.attachmentNote(replies.map(\.body), directory: assets) { lines.append(note) }
        // Earlier entries this conversation hasn't been given, oldest first.
        carried.entryIDs = replies.map(\.id)
        let replyIDs = Set(carried.entryIDs)
        // Nil when this conversation has no record: new, or compacted.
        let seen = seenLedgerEntries(sessionID: owner.id, threadID: owner.threadID, goalID: goal.id)
        // A comment the user deleted has nothing left to read.
        let unseen = { (entry: GoalLedgerEntry) in seen?.ids.contains(entry.id) != true && entry.deletedAt == nil && !replyIDs.contains(entry.id) }
        let gap = entries.filter(unseen)
        func fits(_ list: [GoalLedgerEntry]) -> Bool { list.count <= Self.directReplyGapEntries && list.reduce(0, { $0 + $1.body.count }) <= Self.directReplyGapCharacters }
        // A small gap comes whole. In a long one, only what is new since the conversation
        // last looked: asking a lead to read all of a long discussion before every answer
        // made it page through without reading, and left it nothing to answer from (#237).
        var inline = gap
        if !fits(gap) {
            let newestSeen = seen.flatMap { held in entries.lastIndex { held.ids.contains($0.id) } } ?? -1
            let recent = entries[(newestSeen + 1)...].filter(unseen)
            inline = []
            for entry in recent.reversed() where fits([entry] + inline) { inline.insert(entry, at: 0) }
        }
        if !inline.isEmpty {
            let reason = seen == nil
                ? "These earlier entries restore discussion context for a new conversation or after a compaction."
                : "This conversation hasn't seen these discussion entries yet."
            let items = inline.map { entry in
                var item = Self.ledgerEntryInfo(entry, attachments: assets).filter { !($0.value is NSNull) }
                if entry.actions.isEmpty { item["actions"] = nil }
                if (entry.revision ?? 0) == 0 { item["revision"] = nil }
                return item
            }
            lines.append(reason + "\n<unseen_entries>\n" + PromptText.neutralized(jsonText(items)) + "\n</unseen_entries>")
            carried.entryIDs += inline.map(\.id)
        }
        // Only fingerprint the IDs still missing after this prompt, in ledger order.
        // A retry must repeat the note until the provider accepts it.
        let earlier = gap.count - inline.count
        if earlier > 0 {
            let inlineIDs = Set(inline.map(\.id))
            let missing = gap.lazy.map(\.id).filter { !inlineIDs.contains($0) }
            carried.notifiedGap = Self.fingerprint(missing.joined(separator: "\n"))
        }
        if earlier > 0, carried.notifiedGap != seen?.notifiedGap {
            let path = goalLedgerURL(goal.id).map { ", and rg or tail on `" + PromptText.neutralized($0.path) + "` searches the whole discussion" } ?? ""
            lines.append("\(earlier) earlier discussion entr\(earlier == 1 ? "y isn't" : "ies aren't") in this conversation. Read only what you need for this reply: ymux_read_goal_ledger returns the newest entries and before_id pages back\(path).")
        }
        if let other { lines.append(other) }
        if let overflow { lines.append(overflow) }
        if let guide { lines.append(guide) }
        return (lines.joined(separator: "\n\n"), carried)
    }

    nonisolated static func tagAttribute(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\n", with: " ") + "\""
    }

    /// After the provider accepted the turn: the messages were delivered in it, and what it carried is seen.
    func completeDirectReply(owner: String, _ carried: CarriedReplies) {
        guard state.sessions.contains(where: { $0.id == owner }) else { return }
        let messageIDs = Set(carried.messageIDs)
        state.supervisorUpdates?.removeAll { messageIDs.contains($0.id) }
        noteLedgerSeen(sessionID: owner, goalID: carried.goalID, ids: carried.entryIDs, notifiedGap: carried.notifiedGap)
        if !carried.reviewIDs.isEmpty {
            // A delivery can finish after the owner deletes the review it carried.
            let guides = state.goals?.first(where: { $0.id == carried.goalID })?.reviewGuides ?? []
            let currentIDs = Set(guides.flatMap { $0.comments.flatMap { [$0.id] + $0.replies.map(\.id) } })
            noteReviewSeen(sessionID: owner, ids: carried.reviewIDs.filter(currentIDs.contains))
        }
    }
}
