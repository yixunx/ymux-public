import Foundation

/// Inbox mode (#376): one thing at a time from everything that waits on the user, in
/// ⇧⌘J's order (docs/inbox.md). `InboxQueue` derives the list from the hosts' state, so it's
/// the same after a restart; `InboxSession` keeps which one is current and what the user
/// decided in this session.
///
/// What counts as an item: a human action, an agent's question or approval, a review the lead
/// asked for (with its threads' new replies), a request that links several reviews (one item for
/// all of them, #389), a remote goal's request for a local task, and a background goal's problem.
/// A goal with only unread posts isn't one.
public struct InboxItem: Equatable, Identifiable, Sendable {
    public enum Kind: Hashable, Sendable {
        case action(goalID: String, action: String)
        case attention(sessionID: String, attentionID: String)
        case localTask(goalID: String, taskID: String)
        /// A review: the request that links it (nil when only its threads wait), and what it waits for.
        case review(goalID: String, guideID: String, request: String?)
        /// A request that links several reviews (#389): `requestGuides` are the reviews.
        case reviews(goalID: String, request: String)
        /// A background goal's problem (#295), by its key.
        case problem(goalID: String, key: String)
    }
    public let kind: Kind
    /// When it started waiting; used for queue placement before guide ordering.
    public let date: Date
    /// The remote host it's on (`RemoteHostConfig.id`); nil for this Mac's.
    public let hostID: String?
    /// A review that's the lead's to act on now (`reviewWaitsForLead`): not offered, unless it's
    /// the one in front of the user, who leaves it only when they choose to. For a request that
    /// links several, all of them are.
    public let waitsForLead: Bool
    /// The reviews its request links, in the goal's order: with more than one, the request is
    /// done only when each has been approved.
    public let requestGuides: [String]
    /// Those of `requestGuides` that are the lead's to act on now, for a request that links several.
    public let waitingGuides: [String]
    /// The first ranked guide of an explicitly ordered goal's review item, for its queue slot.
    let reviewRank: Int?
    public init(kind: Kind, date: Date, hostID: String? = nil, waitsForLead: Bool = false, requestGuides: [String] = [], waitingGuides: [String] = [], reviewRank: Int? = nil) {
        self.kind = kind; self.date = date; self.hostID = hostID; self.waitsForLead = waitsForLead; self.requestGuides = requestGuides; self.waitingGuides = waitingGuides
        self.reviewRank = reviewRank
    }
    /// Its identity while it waits: the request's text, the question's, the review's guide.
    public var id: String {
        let host = hostID.map { "host:" + $0 + ":" } ?? ""
        switch kind {
        case .action(let goal, let action): return host + "action:" + goal + ":" + action
        case .attention(let session, let id): return host + "attention:" + session + ":" + id
        case .localTask(let goal, let task): return host + "localTask:" + goal + ":" + task
        case .review(let goal, let guide, _): return host + "review:" + goal + ":" + guide
        case .reviews(let goal, let request): return host + "reviews:" + goal + ":" + request
        case .problem(let goal, let key): return host + "problem:" + goal + ":" + key
        }
    }
    /// The goal it's on; nil for an agent's question outside any goal.
    public var goalID: String? {
        switch kind {
        case .action(let id, _), .localTask(let id, _), .review(let id, _, _), .reviews(let id, _), .problem(let id, _): return id
        case .attention: return nil
        }
    }
    /// The human action a Done completes: the action itself, or the one that asks for the review.
    public var doneAction: String? {
        switch kind {
        case .action(_, let action): return action
        case .review(_, _, let request): return request
        case .reviews(_, let request): return request
        default: return nil
        }
    }
    /// The review guide it shows, if it's one review.
    public var reviewGuideID: String? { if case .review(_, let id, _) = kind { return id }; return nil }
    /// A request that links several reviews.
    public var hasSeveralReviews: Bool { if case .reviews = kind { return true }; return false }
    /// The reviews it's about.
    public var reviewGuides: [String] { reviewGuideID.map { [$0] } ?? (hasSeveralReviews ? requestGuides : []) }
    public var isReview: Bool { reviewGuideID != nil || hasSeveralReviews }
    public func with(hostID: String?) -> InboxItem {
        InboxItem(kind: kind, date: date, hostID: hostID, waitsForLead: waitsForLead, requestGuides: requestGuides, waitingGuides: waitingGuides, reviewRank: reviewRank)
    }
}

extension WorkspaceView {
    /// This host's items, unordered, with the reviews that wait for their lead marked
    /// (`waitsForLead`). Done, snoozed and paused goals have none.
    public func inboxItems() -> [InboxItem] {
        var items: [InboxItem] = []
        for goal in state.goals ?? [] where goal.status != "done" && goalViewStatus(goal) == "active" {
            let entries = goal.ledgerEntries ?? []
            let guides = goal.orderedReviewGuides
            let reviewRanks = goal.reviewGuideOrder == nil ? [:] : Dictionary(guides.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
            func posted(_ action: String) -> Date { entries.last { $0.actions.contains(action) }?.createdAt ?? goal.updatedAt }
            // Actions that ask for a review are part of that review's item.
            var requests: [String: (action: String, date: Date)] = [:]
            for action in goal.humanActions {
                let date = posted(action)
                let linked = goal.reviewsLinked(by: action)
                if linked.isEmpty { items.append(InboxItem(kind: .action(goalID: goal.id, action: action), date: date)); continue }
                // The oldest request for a guide is the one its item shows and completes.
                for id in linked where requests[id].map({ date < $0.date }) ?? true { requests[id] = (action, date) }
            }
            func waitingSince(_ guide: ReviewGuide) -> (asked: Date?, unseen: Date?) {
                (guide.comments.filter { $0.status == .asked }.map(\.latestReplyAt).min(), guide.isListed ? goal.reviewUnseenAt(guide) : nil)
            }
            // One that links several reviews is one item for all of them. It's listed while it's the
            // oldest request for at least one; its reviews' own threads are part of it.
            var several: Set<String> = []
            for action in goal.humanActions where !several.contains(action) {
                let linked = goal.reviewsLinked(by: action)
                guard linked.count > 1 else { continue }
                several.insert(action)
                guard let request = linked.compactMap({ requests[$0] }).first(where: { $0.action == action }) else { continue }
                let linkedGuides = guides.filter { linked.contains($0.id) }
                let dates = linkedGuides.map(waitingSince).flatMap { [$0.asked, $0.unseen] }.compactMap { $0 }
                let waiting = linkedGuides.filter { reviewWaitsForLead(goal, $0) }.map(\.id)
                items.append(InboxItem(kind: .reviews(goalID: goal.id, request: action), date: ([request.date] + dates).min()!,
                                       waitsForLead: waiting.count == linked.count, requestGuides: linked, waitingGuides: waiting,
                                       reviewRank: linked.first.flatMap { reviewRanks[$0] }))
            }
            for guide in guides {
                let (asked, unseen) = waitingSince(guide)
                let request = requests[guide.id]
                if let request, several.contains(request.action) { continue }
                // A hidden or done review waits only when a request links it.
                guard request != nil || (guide.isListed && (asked != nil || unseen != nil)) else { continue }
                let date = [request?.date, asked, unseen].compactMap { $0 }.min() ?? goal.updatedAt
                items.append(InboxItem(kind: .review(goalID: goal.id, guideID: guide.id, request: request?.action), date: date,
                                       waitsForLead: reviewWaitsForLead(goal, guide), requestGuides: request.map { goal.reviewsLinked(by: $0.action) } ?? [],
                                       reviewRank: reviewRanks[guide.id]))
            }
            for task in goal.localTasks ?? [] where task.state == .pending {
                items.append(InboxItem(kind: .localTask(goalID: goal.id, taskID: task.id), date: task.createdAt))
            }
            for problem in goal.backgroundProblems ?? [] {
                items.append(InboxItem(kind: .problem(goalID: goal.id, key: problem.key), date: problem.since))
            }
        }
        let live = Set(state.sessions.filter { !$0.archived }.map(\.id))
        for request in attention where live.contains(request.sessionID) {
            // As on the goal page: a goal that's done asks nothing more.
            if inboxPageGoal(request.sessionID)?.status == "done" { continue }
            items.append(InboxItem(kind: .attention(sessionID: request.sessionID, attentionID: request.id), date: request.receivedAt))
        }
        return items
    }

    /// Whether a review is the lead's to act on: the reviewer sent it something (a comment, a
    /// reply, or a request for a new version) since the lead last did anything in it or asked for
    /// it again, and the lead hasn't finished with the goal's work. Derived, so it's the same
    /// after a restart, and it ends when the lead's work does: then the review is back even if
    /// the lead answered nothing, so a request is never hidden for good.
    public func reviewWaitsForLead(_ goal: Goal, _ guide: ReviewGuide) -> Bool {
        guard let fed = Self.reviewerFeedbackAt(guide), goalIsBusy(goal) else { return false }
        return fed > Self.leadActivityAt(guide, goal: goal)
    }
    /// When the reviewer last sent the lead anything in the review: a comment that wasn't kept
    /// to post later, a reply in a thread, or Update Guide. Nil when they sent nothing.
    static func reviewerFeedbackAt(_ guide: ReviewGuide) -> Date? {
        var dates = [guide.updateRequestedAt].compactMap { $0 }
        for comment in guide.comments {
            if !comment.isAgent, comment.held != true { dates.append(comment.createdAt) }
            dates += comment.replies.filter { $0.authorID == "human" }.map(\.createdAt)
        }
        return dates.max()
    }
    /// When the lead last did something in the review: replied, wrote its own comment, saved a
    /// version, or posted (again) the request that links it.
    static func leadActivityAt(_ guide: ReviewGuide, goal: Goal) -> Date {
        var dates = [guide.createdAt] + guide.versions.map(\.createdAt)
        for comment in guide.comments {
            if comment.isAgent { dates.append(comment.createdAt) }
            dates += comment.replies.filter { $0.authorID != "human" }.map(\.createdAt)
        }
        let entries = goal.ledgerEntries ?? []
        for action in goal.humanActions where LedgerMarkdown.reviewGuideIDs(in: action).contains(guide.id) {
            if let date = entries.last(where: { $0.actions.contains(action) })?.createdAt { dates.append(date) }
        }
        return dates.max() ?? guide.createdAt
    }
}

extension WorkspaceView {
    private func inboxPageGoal(_ session: String) -> Goal? { pageGoalID(ofSession: session).flatMap { id in state.goals?.first { $0.id == id } } }
    private func inboxGoal(_ item: InboxItem) -> Goal? { item.goalID.flatMap { id in state.goals?.first { $0.id == id } } }
    /// Whether an item's action is still open on this host, on a goal that isn't done or snoozed.
    public func inboxActionIsOpen(_ item: InboxItem, action: String) -> Bool {
        guard let goal = inboxGoal(item), goal.status != "done", goalViewStatus(goal) == "active" else { return false }
        return goal.humanActions.contains(action)
    }
    /// Whether an item can be shown: its goal, its review or its agent is still on this host.
    public func inboxItemIsHere(_ item: InboxItem) -> Bool {
        if case .attention(let session, _) = item.kind { return state.sessions.contains { $0.id == session } }
        guard let goal = inboxGoal(item) else { return false }
        return item.reviewGuideID.map { id in goal.reviewGuides?.contains { $0.id == id } == true } ?? true
    }
    /// Whether the whole goal is Done, independently of what became of the request.
    public func inboxGoalIsDone(_ item: InboxItem) -> Bool {
        if case .attention(let session, _) = item.kind { return inboxPageGoal(session)?.status == "done" }
        return inboxGoal(item)?.status == "done"
    }
    /// The user's last reply to, or completion of, the item's action, by its discussion entry's
    /// ID. The session notes it when the item comes up: a different one later is what became of
    /// it. (IDs rather than times: a remote host's clock isn't this Mac's.)
    public func inboxHumanEntry(_ item: InboxItem) -> String? {
        item.doneAction.flatMap { inboxGoal(item)?.humanEntry(ofAction: $0)?.id }
    }
    /// Whether the user themselves ended the item: answered or completed its action, or closed its goal.
    public func inboxUserEnded(_ item: InboxItem, baseline: String?) -> Bool {
        if let entry = inboxHumanEntry(item), entry != baseline { return true }
        return (item.goalID == nil ? nil : inboxGoal(item))?.wasClosedByUser ?? false
    }
    /// What became of an item that's no longer in the queue (`InboxSession`).
    public func inboxOutcome(_ item: InboxItem, baseline: String?) -> InboxSession.Outcome {
        if case .attention(let session, let id) = item.kind {
            if id.hasPrefix(Coordinator.askedPrefix) {
                // A remote host doesn't say how a question ended.
                let asked = state.sessions.first { $0.id == session }?.askedQuestions?.first { Coordinator.askedID(session, $0) == id }
                guard let asked else { return .closed }
                if asked.questions.contains(where: { $0.outcome == .dismissed }) { return .dismissed }
            }
            guard let goal = inboxPageGoal(session), goal.status == "done" else { return .answered }
            return goal.wasClosedByUser ? .goalDone : .closed
        }
        guard let goal = inboxGoal(item) else { return .closed }
        if let action = item.doneAction, let entry = goal.humanEntry(ofAction: action), entry.id != baseline { return entry.kind == "reply" ? .replied : .done }
        if goal.status == "done" { return goal.wasClosedByUser ? .goalDone : .closed }
        if goalViewStatus(goal) == "snoozed" { return .snoozed }
        switch item.kind {
        case .action: return .closed
        case .problem(_, let key):
            return goal.dismissedBackgroundProblemKeys?.contains(key) == true || goal.lastDismissedBackgroundProblemKey == key ? .dismissed : .closed
        case .attention: return .answered
        // Its lead cancels a request it no longer needs; the user's answers leave other states.
        case .localTask(_, let id): return goal.localTasks?.first { $0.id == id }.map { $0.state == .cancelled } ?? true ? .closed : .answered
        case .review(_, let guideID, _):
            guard let guide = goal.reviewGuides?.first(where: { $0.id == guideID }) else { return .closed }
            return reviewWaitsForLead(goal, guide) ? .parked : .read
        // The lead took the request back; or it waits for the lead (with approvals, the session knows).
        case .reviews(_, let request):
            let guides = goal.orderedReviewGuides.filter { item.requestGuides.contains($0.id) }
            guard goal.humanActions.contains(request), !guides.isEmpty else { return .closed }
            return guides.allSatisfy { reviewWaitsForLead(goal, $0) } ? .parked : .read
        }
    }
    /// A review in front of the user that has left the queue without them ending it: they've seen
    /// its replies, or answered its threads, or the lead took the request back. It stays theirs to
    /// read and comment on until they go on. Nil when it's over.
    public func inboxHeldReview(_ item: InboxItem, baseline: String?) -> InboxItem? {
        guard item.isReview, let goal = inboxGoal(item), goal.status != "done", goalViewStatus(goal) == "active", !inboxUserEnded(item, baseline: baseline) else { return nil }
        let guides = goal.orderedReviewGuides.filter { item.reviewGuides.contains($0.id) && $0.removedAt == nil }
        guard !guides.isEmpty else { return nil }
        let waiting = guides.filter { reviewWaitsForLead(goal, $0) }.map(\.id)
        if case .review(let goalID, let guideID, _) = item.kind {
            return InboxItem(kind: .review(goalID: goalID, guideID: guideID, request: nil), date: item.date, hostID: item.hostID, waitsForLead: !waiting.isEmpty)
        }
        // Its request isn't open any more, so nothing in it can be approved (`isOpen`).
        return InboxItem(kind: item.kind, date: item.date, hostID: item.hostID, waitsForLead: waiting.count == guides.count, requestGuides: guides.map(\.id), waitingGuides: waiting)
    }
    /// A guide marked Done counts toward approval of the request that links it.
    public func inboxReviewIsDone(_ item: InboxItem, guideID: String) -> Bool {
        inboxGoal(item)?.reviewGuides?.first(where: { $0.id == guideID })?.removedAt != nil
    }
    /// What the user approves when they approve a review: its latest version and everything agents
    /// have said in it. An approval counts only while this stays the same.
    public func inboxReviewMark(_ item: InboxItem, guideID: String) -> String? {
        guard let guide = inboxGoal(item)?.reviewGuides?.first(where: { $0.id == guideID }) else { return nil }
        let said = guide.comments.reduce(0) { $0 + ($1.isAgent ? 1 : 0) + $1.replies.filter { $0.authorID != "human" }.count }
        return "\(guide.latest?.number ?? 0):\(said)"
    }
    /// The text an item's action was edited into, if it was (#159).
    public func inboxEditedAction(_ item: InboxItem) -> String? {
        guard let id = item.goalID, let action = item.doneAction else { return nil }
        return state.goals?.first { $0.id == id }?.editedAction(from: action)
    }
}

/// Which of the goal page's own rows Inbox mode leaves out (#376): the sidebar card shows the
/// current goal's requests in full (#399), so their rows aren't repeated there. Collapsed to a
/// bar, the card isn't shown, and without Inbox mode nothing changes.
public enum InboxPanel {
    public enum Mode: Sendable { case off, card, bar }
    /// The card's rows. With the item paused (#388), the card isn't shown either.
    public static func hidden(_ mode: Mode, rows: [InboxItem], paused: Bool = false) -> InboxHidden? {
        mode == .card && !paused && !rows.isEmpty ? InboxHidden(items: rows) : nil
    }
}

/// The requests the Inbox card shows, which the goal page's Needs-you panel leaves out.
public struct InboxHidden: Equatable, Sendable {
    public let items: [InboxItem]
    public init(items: [InboxItem]) { self.items = items }
    public func coversAction(goalID: String, action: String) -> Bool { items.contains { $0.coversAction(goalID: goalID, action: action) } }
    /// A session's question row: only when the card shows each of its requests.
    public func coversSession(_ sessionID: String, requests: [String]) -> Bool {
        let shown = Set(items.compactMap { item -> String? in if case .attention(let id, let request) = item.kind, id == sessionID { return request }; return nil })
        return !requests.isEmpty && Set(requests).isSubset(of: shown)
    }
    public func coversTask(_ taskID: String) -> Bool { items.contains { $0.coversTask(taskID) } }
    public func coversProblem(_ key: String) -> Bool { items.contains { $0.coversProblem(key) } }
}

extension InboxItem {
    public func coversAction(goalID: String, action: String) -> Bool {
        guard let mine = doneAction, self.goalID == goalID else { return false }
        return mine == action
    }
    /// A session's question row: only when the current item is its one request.
    public func coversSession(_ sessionID: String, requests: [String]) -> Bool {
        if case .attention(let id, let request) = kind { return id == sessionID && requests == [request] }
        return false
    }
    public func coversTask(_ taskID: String) -> Bool { if case .localTask(_, let id) = kind { return id == taskID }; return false }
    public func coversProblem(_ key: String) -> Bool { if case .problem(_, let mine) = kind { return mine == key }; return false }
}

extension WorkspaceView {
    /// The item a discussion entry's notification is about (#388), of its goal's: the request it
    /// added (also as the user reworded it), the local task it asks for, the problem it reports, or
    /// a review it links. Nil when it's about none of them.
    public func inboxItem(notifiedBy entry: GoalLedgerEntry, goalID: String, among items: [InboxItem]) -> InboxItem? {
        guard let goal = state.goals?.first(where: { $0.id == goalID }) else { return nil }
        let requests = Set(entry.actions + entry.actions.compactMap(goal.editedAction(from:)))
        if let item = items.first(where: { $0.doneAction.map(requests.contains) ?? false }) { return item }
        if let task = localTask(askedIn: entry, of: goal), let item = items.first(where: { $0.coversTask(task.id) }) { return item }
        if GoalNotification.isBackgroundAlert(entry) {
            return items.first { item in
                guard case .problem(_, let key) = item.kind else { return false }
                return goal.backgroundProblems?.contains { $0.key == key && entry.body.hasSuffix($0.reason) } ?? false
            } ?? items.first { if case .problem = $0.kind { return true }; return false }
        }
        let guides = LedgerMarkdown.reviewGuideIDs(in: entry.body)
        return items.first { !guides.isDisjoint(with: $0.reviewGuides) }
    }
    /// Whether a review's page opens on its comments (#376): the lead asks something there, or
    /// replied since it was last seen. A new version alone opens it where the reviewer left off.
    public func reviewOpensOnComments(_ goal: Goal, _ guide: ReviewGuide) -> Bool {
        if guide.comments.contains(where: { $0.status == .asked }) { return true }
        guard let seenSince = goal.reviewUnseenAt(guide) else { return false }
        return guide.comments.contains { $0.replies.contains { $0.authorID != "human" && $0.createdAt >= seenSince } }
    }
    /// Comments and replies the reviewer sent to the lead in a review.
    public func reviewCommentsSent(_ guide: ReviewGuide) -> Int {
        guide.comments.reduce(0) { $0 + (!$1.isAgent && $1.held != true ? 1 : 0) + $1.replies.filter { $0.authorID == "human" }.count }
    }
    /// Steps of the latest version the reviewer marked viewed, for the card (not checked against the diff).
    public func reviewStepsViewed(_ guide: ReviewGuide) -> (viewed: Int, total: Int) {
        let steps = guide.latest?.steps ?? []
        return (steps.filter { guide.viewed[$0.id] != nil }.count, steps.count)
    }
}

/// One of the reviews a request links, as its card and the bar's menu list it (#389).
public struct InboxReviewRow: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    /// Steps of its latest version marked viewed.
    public let viewed: Int, steps: Int
    /// Comments and replies the reviewer sent.
    public let sent: Int
    /// Its threads with a question for the user.
    public let asks: Int
    /// The lead replied, or saved a version, since the user last looked.
    public let newReply: Bool, newVersion: Bool
    public let waitsForLead: Bool
    /// What the row says under the name: what's there for the user first, then how far they are.
    public func detail(approved: Bool) -> String {
        var parts: [String] = approved ? ["Approved"] : []
        if asks > 0 { parts.append("Asks you") }
        if newReply { parts.append("New reply") } else if newVersion { parts.append("New version") }
        if waitsForLead, !approved { parts.append("Waiting for the lead") }
        if !approved { parts.append("Viewed \(viewed) of \(steps) step\(steps == 1 ? "" : "s")") }
        if sent > 0 { parts.append("\(sent) comment\(sent == 1 ? "" : "s") sent") }
        return parts.joined(separator: " · ")
    }
}

extension WorkspaceView {
    /// The reviews a request links, in the goal's order.
    public func inboxReviewRows(_ item: InboxItem) -> [InboxReviewRow] {
        guard item.hasSeveralReviews, let goal = inboxGoal(item) else { return [] }
        return goal.orderedReviewGuides.filter { item.requestGuides.contains($0.id) }.map { guide in
            let steps = reviewStepsViewed(guide), since = goal.reviewUnseenAt(guide)
            let replied = since.map { since in guide.comments.contains { $0.replies.contains { $0.authorID != "human" && $0.createdAt >= since } } } ?? false
            return InboxReviewRow(id: guide.id, name: guide.name, viewed: steps.viewed, steps: steps.total, sent: reviewCommentsSent(guide),
                                  asks: guide.comments.filter { $0.status == .asked }.count, newReply: replied,
                                  newVersion: since != nil && guide.versions.count > 1, waitsForLead: reviewWaitsForLead(goal, guide))
        }
    }
}

public enum InboxQueue {
    /// Every host's items, also the reviews that wait for their lead (`InboxItem.waitsForLead`), in ⇧⌘J's order: questions outside any goal first, then the goals in
    /// `rows` (the merged sidebar's rows that need you), then goals with only a review's reply or
    /// a problem. Within a goal, review items with an explicit guide order use its review slots.
    public static func items(local: WorkspaceView, remotes: [HostNavigation.Remote], rows: [String]) -> [InboxItem] {
        var items = local.inboxItems()
        let owned = HostNavigation.ownedGoalIDs(local: local, remotes: remotes)
        var views: [String: WorkspaceView] = [:]
        for remote in remotes where views[remote.hostID] == nil {
            views[remote.hostID] = remote.view
            let goals = owned[remote.hostID] ?? []
            for item in remote.view.inboxItems() {
                guard let id = remote.view.inboxPageGoalID(item), goals.contains(id) else { continue }
                items.append(item.with(hostID: remote.hostID))
            }
        }
        func page(_ item: InboxItem) -> String? {
            if let id = item.goalID { return id }
            if case .attention(let session, _) = item.kind { return (item.hostID.flatMap { views[$0] } ?? local).pageGoalID(ofSession: session) }
            return nil
        }
        let rank = Dictionary(rows.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        // Requests posted together stay in the order their goal lists them.
        func order(_ a: (offset: Int, element: InboxItem), _ b: (offset: Int, element: InboxItem)) -> Bool {
            a.element.date == b.element.date ? a.offset < b.offset : a.element.date < b.element.date
        }
        var groups: [String: [InboxItem]] = [:], arrival: [String] = []
        // Questions outside any goal are one Inbox item per agent (#399): kept together, by its first.
        var loose: [String: [InboxItem]] = [:], agents: [String] = []
        for (_, item) in items.enumerated().sorted(by: order) {
            guard let goal = page(item) else {
                let agent: String = { if case .attention(let session, _) = item.kind { return (item.hostID ?? "") + "\u{1}" + session }; return item.id }()
                if loose[agent] == nil { agents.append(agent) }
                loose[agent, default: []].append(item)
                continue
            }
            if groups[goal] == nil { arrival.append(goal) }
            groups[goal, default: []].append(item)
        }
        let listed = arrival.filter { rank[$0] != nil }.sorted { rank[$0]! < rank[$1]! }
        return agents.flatMap { loose[$0] ?? [] } + (listed + arrival.filter { rank[$0] == nil }).flatMap { orderedReviews(in: groups[$0] ?? []) }
    }

    /// Reorder within the slots already occupied by reviews. Other items and the
    /// goal's priority still come from the chronological queue.
    private static func orderedReviews(in items: [InboxItem]) -> [InboxItem] {
        let slots = items.indices.filter { items[$0].reviewRank != nil }
        guard slots.count > 1 else { return items }
        let sorted = slots.sorted {
            let a = items[$0].reviewRank!, b = items[$1].reviewRank!
            return a == b ? $0 < $1 : a < b
        }
        var result = items
        for (slot, source) in zip(slots, sorted) { result[slot] = items[source] }
        return result
    }

    /// How many of `items(local:remotes:rows:)` don't wait for their lead, from each host's
    /// tally (`WorkspaceView.inboxTally`): all of this Mac's, and a remote host's on the
    /// goals it shows (`HostNavigation.ownedGoalIDs`). The sidebar's Inbox row shows it.
    public static func count(local: InboxTally, remotes: [(hostID: String, tally: InboxTally)], owned: [String: Set<String>]) -> Int {
        var seen = Set<String>(), count = local.total
        for remote in remotes where seen.insert(remote.hostID).inserted {
            let goals = owned[remote.hostID] ?? []
            for (goal, n) in remote.tally.byGoal where goals.contains(goal) { count += n }
        }
        return count
    }
}

/// One host's Inbox items that don't wait for their lead (`InboxItem.waitsForLead`): all
/// of them, and by the goal whose page shows them. Each host's projection keeps its own
/// (`WorkspaceProjection.inbox`), so the sidebar's count adds them up (`InboxQueue.count`)
/// instead of listing every host's items again when one of them changes.
public struct InboxTally: Equatable, Sendable {
    public var total = 0
    public var byGoal: [String: Int] = [:]
    public init(total: Int = 0, byGoal: [String: Int] = [:]) { self.total = total; self.byGoal = byGoal }
}

extension WorkspaceView {
    public func inboxTally() -> InboxTally {
        var tally = InboxTally()
        for item in inboxItems() where !item.waitsForLead {
            tally.total += 1
            if let goal = inboxPageGoalID(item) { tally.byGoal[goal, default: 0] += 1 }
        }
        return tally
    }

    /// The goal whose page shows the item: its goal, or for a question the goal of its
    /// agent (`pageGoalID(ofSession:)`). A remote host's item counts only on a goal it shows.
    func inboxPageGoalID(_ item: InboxItem) -> String? {
        if let id = item.goalID { return id }
        if case .attention(let session, _) = item.kind { return pageGoalID(ofSession: session) }
        return nil
    }
}

extension Goal {
    /// An action the user changed in place (#159): the text it became, from the discussion's record.
    func editedAction(from action: String) -> String? {
        ledgerEntries?.last { $0.authorID == "human" && $0.kind == "actions" && $0.quotedAction == action }?.actions.first
    }
    /// The entry the user's own closing adds (`setGoalStatus`), on every version so far.
    static let closedByUserEntry = "Marked the goal complete."
    /// Whether the user marked this done goal done, on any of their devices, rather than its lead
    /// (agents can close subgoals). Closing records both at one moment, on the goal's own host:
    /// `completedAt` and the closer's status entry (`setGoalStatus`, `updateGoal`).
    var wasClosedByUser: Bool {
        guard status == "done", let completedAt else { return false }
        return ledgerEntries?.last { $0.authorID == "human" && $0.kind == "status" && $0.body == Self.closedByUserEntry && abs($0.createdAt.timeIntervalSince(completedAt)) < 0.01 } != nil
    }
    /// The user's last discussion entry that answers or completes an action.
    func humanEntry(ofAction action: String) -> GoalLedgerEntry? {
        ledgerEntries?.last { $0.authorID == "human" && $0.quotedAction == action && ["reply", "completion"].contains($0.kind) }
    }
    /// The goal's reviews an action links, in the goal's order.
    func reviewsLinked(by action: String) -> [String] {
        let ids = LedgerMarkdown.reviewGuideIDs(in: action)
        return ids.isEmpty ? [] : orderedReviewGuides.map(\.id).filter(ids.contains)
    }
}
