import Foundation
#if canImport(Combine)
import Combine
#endif

/// Inbox mode's state for one window (#376): the item in front of the user, the ones passed
/// over, what was handled, and a Done waiting to be saved. One Inbox item is a goal (#399): the
/// card lists what the goal needs (`rows`), `current` is the row chosen in it, and Next, Previous
/// and the count go by goal (`groupKey`); Done, Undo and what became of a request stay per
/// request. Nothing acts on an item that isn't on the window's page (#388). The queue itself is
/// `InboxQueue`'s; the session re-reads it whenever the hosts change (`refresh`). The window keeps
/// it after the user leaves Inbox mode and goes on with it when they come back (`reenter`, #398);
/// nothing here is saved, so it ends with the window or the app.
@MainActor public final class InboxSession: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()
    #endif

    /// What became of an item that left the queue.
    public enum Outcome: Equatable, Sendable {
        case done, replied, answered, snoozed, parked, read, dismissed
        /// The user marked its goal done.
        case goalDone
        /// The lead took it back, or closed its goal.
        case closed
        public var label: String {
            switch self {
            case .done: return "Done"
            case .replied: return "Replied"
            case .answered: return "Answered"
            case .snoozed: return "Snoozed"
            case .parked: return "Comments sent · waiting for the lead"
            case .read: return "Read"
            case .goalDone: return "Goal marked done"
            case .closed: return "Closed"
            case .dismissed: return "Dismissed"
            }
        }
    }
    /// A Done the user can still undo: the action completes after `undoDelay`, unless it's the
    /// approval of one of several reviews its request links (`completes` false), which stays in front.
    public struct PendingDone: Equatable, Sendable {
        public let item: InboxItem
        public let goalID: String
        public let action: String
        public let requestID: String
        public let completes: Bool
        /// The review it approves.
        public let guideID: String?
        public init(item: InboxItem, goalID: String, action: String, requestID: String, completes: Bool = true, guideID: String? = nil) {
            self.item = item
            self.goalID = goalID
            self.action = action
            self.requestID = requestID
            self.completes = completes
            self.guideID = guideID
        }
    }
    /// One of the current goal's requests on the card (#399), and where it stands.
    public enum RowState: Equatable, Sendable {
        case open
        /// A review the lead has to act on first.
        case waitsForLead
        /// Done, waiting for its undo.
        case pending
        case over(Outcome)
    }
    public struct Row: Equatable, Identifiable, Sendable {
        public let item: InboxItem
        public let state: RowState
        public var id: String { item.id }
    }
    /// What the window's page shows: the goal (nil for a page without one) and the review, if it's one.
    public struct Page: Equatable, Sendable {
        public let goalID: String?
        public let reviewGuideID: String?
        public init(goalID: String?, reviewGuideID: String? = nil) { self.goalID = goalID; self.reviewGuideID = reviewGuideID }
    }
    /// How long a Done can be undone.
    public nonisolated static let undoDelay: TimeInterval = 6

    /// What the session needs from the app.
    public struct Host {
        /// The queue now, in order.
        public var items: () -> [InboxItem]
        /// Whether an action is still open on its host.
        public var isOpen: (_ item: InboxItem, _ action: String) -> Bool
        /// What became of an item that isn't in the queue any more, given the user's last answer
        /// to it when it came up (`humanEntry`).
        public var outcome: (_ item: InboxItem, _ baseline: String?) -> Outcome
        /// The user's last reply to, or completion of, the item's action, by its entry's ID.
        public var humanEntry: (InboxItem) -> String?
        /// Whether the user themselves ended the item.
        public var userEnded: (_ item: InboxItem, _ baseline: String?) -> Bool
        /// The item as it stays in front of the user after leaving the queue; nil when it's over.
        public var held: (_ item: InboxItem, _ baseline: String?) -> InboxItem?
        /// What an approval of one of the item's reviews covers; another value later voids it.
        public var reviewMark: (_ item: InboxItem, _ guideID: String) -> String?
        /// Whether the user marked the review guide itself Done.
        public var reviewIsDone: (_ item: InboxItem, _ guideID: String) -> Bool
        /// The action an edit in place turned an item's action into, if it was one.
        public var edited: (_ item: InboxItem) -> String?
        /// Completes the action on its host; throws when it can't.
        public var complete: (PendingDone) throws -> Void
        /// Replies to an action on its host; throws when it can't.
        public var answer: (_ item: InboxItem, _ reply: String, _ requestID: String) throws -> Void
        /// Whether an answer or completion is still on its way to a remote host.
        public var isSending: (_ item: InboxItem, _ requestID: String) -> Bool
        /// Whether an item can still be shown: its goal (or agent, or review) is on its host.
        public var isAvailable: (_ item: InboxItem) -> Bool
        /// Whether the item's goal is Done, even when its page can still be shown.
        public var isGoalDone: (_ item: InboxItem) -> Bool
        /// The goal whose page shows an item; nil for an agent's question outside any goal, which
        /// any page shows.
        public var pageGoal: (_ item: InboxItem) -> String?
        /// Runs `body` after a delay; the returned closure cancels it.
        public var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void
        public init(items: @escaping () -> [InboxItem], isOpen: @escaping (InboxItem, String) -> Bool, outcome: @escaping (InboxItem, String?) -> Outcome,
                    humanEntry: @escaping (InboxItem) -> String?, userEnded: @escaping (InboxItem, String?) -> Bool, held: @escaping (InboxItem, String?) -> InboxItem?,
                    reviewMark: @escaping (InboxItem, String) -> String?, reviewIsDone: @escaping (InboxItem, String) -> Bool = { _, _ in false },
                    edited: @escaping (InboxItem) -> String?, complete: @escaping (PendingDone) throws -> Void,
                    answer: @escaping (InboxItem, String, String) throws -> Void = { _, _, _ in throw YmuxError.message("This host can't answer requests") },
                    isSending: @escaping (InboxItem, String) -> Bool = { _, _ in false }, isAvailable: @escaping (InboxItem) -> Bool = { _ in true },
                    isGoalDone: @escaping (InboxItem) -> Bool = { _ in false }, pageGoal: @escaping (InboxItem) -> String? = { $0.goalID }, schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void) {
            self.items = items; self.isOpen = isOpen; self.outcome = outcome; self.humanEntry = humanEntry; self.userEnded = userEnded; self.held = held
            self.reviewMark = reviewMark; self.reviewIsDone = reviewIsDone; self.edited = edited; self.complete = complete; self.answer = answer; self.isSending = isSending; self.isAvailable = isAvailable; self.isGoalDone = isGoalDone; self.pageGoal = pageGoal; self.schedule = schedule
        }
    }
    /// A snapshot of the goal keys in the sidebar section that opened this session.
    public struct Scope: Identifiable {
        public enum Kind: String, CaseIterable {
            case group = "Groups", status = "Status", project = "Projects"
        }

        public let id: String
        public let title: String
        public let kind: Kind
        public let goalKeys: Set<String>

        public init(id: String, title: String, kind: Kind, goalKeys: Set<String>) {
            self.id = id
            self.title = title
            self.kind = kind
            self.goalKeys = goalKeys
        }

        public func contains(_ item: InboxItem, goalID: String?) -> Bool {
            guard let goalID else { return false }
            return goalKeys.contains(SidebarOrder.key(host: item.hostID, goal: goalID))
        }
    }

    public let scope: Scope?
    private let host: Host
    private let now: () -> Date

    // MARK: By goal (#399)

    /// The Inbox item a request belongs to: its goal on its host, or for a question outside any
    /// goal, its agent.
    public func groupKey(_ item: InboxItem) -> String {
        let hostID = item.hostID ?? ""
        if let goal = host.pageGoal(item) { return goalGroupKey(goal, hostID: item.hostID) }
        if case .attention(let session, _) = item.kind { return hostID + "\u{1}agent:" + session }
        return hostID + "\u{1}item:" + item.id
    }
    private func goalGroupKey(_ goalID: String, hostID: String?) -> String { (hostID ?? "") + "\u{1}goal:" + goalID }
    private func groupKey(ofID id: String) -> String? { (seen[id] ?? known[id]).map(groupKey) }
    /// Each goal's requests in the order the card lists them; a new one joins in its queue place
    /// and a handled one keeps its place.
    private var rowOrder: [String: [String]] = [:]
    /// Everything the queue holds now, also the reviews that wait for their lead, which the card lists.
    private var known: [String: InboxItem] = [:]
    /// The row last chosen in each goal: coming back to the goal goes on there.
    private var lastRow: [String: String] = [:]
    private func noteRows(_ items: [InboxItem]) {
        known = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var lists: [String: [String]] = [:], keys: [String] = []
        for item in items {
            let key = groupKey(item)
            if lists[key] == nil { keys.append(key) }
            lists[key, default: []].append(item.id)
        }
        if let current { let key = groupKey(current); if lists[key] == nil { keys.append(key); lists[key] = [] } }
        for key in keys {
            var order = rowOrder[key] ?? []
            let list = lists[key] ?? []
            for (index, id) in list.enumerated() where !order.contains(id) {
                if let before = list[..<index].last(where: order.contains), let at = order.firstIndex(of: before) { order.insert(id, at: at + 1) }
                else if let after = list[(index + 1)...].first(where: order.contains), let at = order.firstIndex(of: after) { order.insert(id, at: at) }
                else { order.append(id) }
            }
            if let current, groupKey(current) == key, !order.contains(current.id) { order.append(current.id) }
            rowOrder[key] = order
        }
    }
    /// The current goal's requests, as the card lists them: the open ones, the ones that wait for
    /// the lead, and those handled in this session, each in its place.
    public var rows: [Row] {
        guard let current else { return [] }
        let open = Dictionary((remaining + Array(kept.values)).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return (rowOrder[groupKey(current)] ?? [current.id]).compactMap { id in
            if id == current.id { return Row(item: current, state: currentOutcome.map { .over($0) } ?? (pending?.item.id == id && pending?.completes == true ? .pending : waitsForLead(current) ? .waitsForLead : .open)) }
            guard let item = open[id] ?? seen[id] ?? known[id], host.isAvailable(item) else { return nil }
            if pending?.item.id == id, pending?.completes == true { return Row(item: item, state: .pending) }
            if let sent = sent[id] { return Row(item: item, state: .over(sent.outcome)) }
            if let outcome = handled[id] { return Row(item: item, state: .over(outcome)) }
            if let item = open[id] { return Row(item: item, state: waitsForLead(item) ? .waitsForLead : .open) }
            if let item = known[id], item.waitsForLead { return Row(item: item, state: .waitsForLead) }
            return nil
        }
    }
    /// How many of a goal's requests are handled, for a goal with more than one.
    public var groupProgress: (done: Int, total: Int)? {
        let rows = rows
        guard rows.count > 1 else { return nil }
        return (rows.filter { if case .open = $0.state { return false }; if case .waitsForLead = $0.state { return false }; return true }.count, rows.count)
    }
    /// A request of the goal that the user can still act on.
    private func isOpenRow(_ item: InboxItem) -> Bool {
        remaining.contains { $0.id == item.id } && handled[item.id] == nil && !isCompleting(item.id) && !waitsForLead(item)
            && !(item.id == current?.id && currentOutcome != nil)
    }
    /// The goal's next request that's still open after `item`, else its first one.
    private func nextOpenRow(after item: InboxItem) -> InboxItem? {
        let key = groupKey(item)
        let order = rowOrder[key] ?? []
        let open = remaining.filter { groupKey($0) == key && $0.id != item.id && isOpenRow($0) }
        let index = order.firstIndex(of: item.id) ?? -1
        func rank(_ candidate: InboxItem) -> Int { order.firstIndex(of: candidate.id) ?? Int.max }
        return open.filter { rank($0) > index && rank($0) != Int.max }.min { rank($0) < rank($1) }
            ?? open.min { rank($0) < rank($1) }
    }
    /// Whether nothing of the goal is open any more.
    private func groupIsOver(_ item: InboxItem) -> Bool {
        let key = groupKey(item)
        return !remaining.contains { groupKey($0) == key && isOpenRow($0) } && !(kept.values.contains { groupKey($0) == key })
    }
    /// The row to open a goal on: the one last chosen while it's still there, else the first open one.
    private func entering(_ target: InboxItem, toOpen: Bool = true) -> InboxItem {
        let key = groupKey(target)
        if let id = lastRow[key], id != target.id, let row = remaining.first(where: { $0.id == id }), isOpenRow(row) || !toOpen { return row }
        if toOpen, !isOpenRow(target), let row = nextOpenRow(after: target) { return row }
        return target
    }
    /// Chooses another of the current goal's requests: the page follows it. Nothing is passed over.
    @discardableResult public func choose(_ item: InboxItem) -> Bool {
        guard let current, !isPaused, groupKey(item) == groupKey(current), let row = rows.first(where: { $0.id == item.id }) else { return false }
        if row.id == current.id { return true }
        select(row.item)
        refresh()
        return true
    }

    @Published public private(set) var current: InboxItem?
    /// What became of the current item after it left the queue; nil while it's open. It stays
    /// in front of the user until they go on.
    @Published public private(set) var currentOutcome: Outcome?
    /// The queue without the items passed over, nor one being completed.
    @Published public private(set) var remaining: [InboxItem] = []
    @Published public private(set) var pending: PendingDone?
    /// A problem to tell the user about, such as a Done that couldn't be saved.
    @Published public var notice: String?

    /// Keys the session has shown, and the ones that have left the queue since.
    private var seen: [String: InboxItem] = [:]
    private var handled: [String: Outcome] = [:]
    private var handledOrder: [String] = []
    /// Items passed over, oldest first; they're behind the others in the queue.
    private var passed: [String] = []
    /// Looked at before the current item, oldest first, each with what was passed over then (so
    /// going back also counts as it did then); and the items gone back from, nearest last. An
    /// item is in one of them at most, and Next goes through `ahead` before the queue.
    private var trail: [(item: InboxItem, passed: [String])] = []
    private var ahead: [InboxItem] = []
    /// Those in `ahead` the user was taken from (`follow`), where Next returns to while they're
    /// still open; and which item they were taken to, for page history's Forward.
    private var interrupted: Set<String> = []
    private var takenFrom: [String: String] = [:]
    /// An item the app couldn't open (its page isn't to be had), so it can't be gone back to.
    private var unreachable: String?
    /// Items the user went on from that weren't theirs to act on any more (handled, parked, read,
    /// approved). Going back to one shows what became of it, unless it's back in the queue.
    private var left: Set<String> = []
    /// Items that became another one (`followEdits`), for page history's older entries.
    private var renamed: [String: String] = [:]
    private func followed(_ item: InboxItem) -> InboxItem {
        var id = item.id
        while let next = renamed[id] { id = next }
        return seen[id] ?? item
    }
    /// Items gone back from that left the queue but are still the user's (`Host.held`).
    private var kept: [String: InboxItem] = [:]
    /// The current item was over when the user came back to it, so nothing moves them on from it.
    public private(set) var currentIsRevisited = false
    private var cancelPending: (() -> Void)?
    /// The user's last answer to an item's action when the item came up, by item and action.
    private var baselines: [String: String?] = [:]
    private func baselineKey(_ item: InboxItem) -> String { item.id + "\u{1}" + (item.doneAction ?? "") }
    private func baseline(_ item: InboxItem) -> String? { baselines[baselineKey(item)] ?? nil }
    /// The reviews approved in this session, by the request that links them, with what each
    /// approval covered. They count for that request only, as long as they stay valid.
    private struct Approvals { let item: InboxItem; let baseline: String?; var marks: [String: String] = [:] }
    private var approvals: [String: Approvals] = [:]
    private func approvalKey(_ item: InboxItem) -> String? {
        guard item.isReview, let goal = item.goalID, let request = item.doneAction else { return nil }
        return (item.hostID ?? "") + "\u{1}" + goal + "\u{1}" + request
    }
    /// Whether a review counts toward approval: its guide is Done, or the user approved
    /// it for this request and it is still as it was then.
    public func isApproved(_ item: InboxItem, _ guideID: String) -> Bool {
        if item.hasSeveralReviews, host.reviewIsDone(item, guideID) { return true }
        guard let key = approvalKey(item), let mark = approvals[key]?.marks[guideID] else { return false }
        return mark == host.reviewMark(item, guideID)
    }
    /// How far a request that links several reviews is: the reviews approved and all of them.
    /// Nil for anything else.
    public func approval(_ item: InboxItem) -> (approved: Int, total: Int)? {
        guard item.hasSeveralReviews else { return nil }
        return (item.requestGuides.filter { isApproved(item, $0) }.count, item.requestGuides.count)
    }
    /// What the window's page shows; nil until the app says.
    @Published public private(set) var page: Page?
    /// The review of a request with several that was looked at last, by item: the user comes back to it.
    private var lastViewed: [String: String] = [:]
    /// The window's page changed.
    public func show(_ page: Page) {
        if page != self.page { self.page = page }
        if !isAway { unreachable = nil }
        noteAway()
        if let current, let guide = viewedReview(current) { lastViewed[current.id] = guide }
    }
    /// The app opened the current item: if its page still isn't there, it can't be.
    public func opened() { unreachable = isAway ? current?.id : nil }
    /// Whether the page shows the item: its goal, in any tab or review of that goal, counts.
    public func isShowing(_ item: InboxItem) -> Bool {
        guard let page, let goal = host.pageGoal(item) else { return true }
        return page.goalID == goal
    }
    /// The user went somewhere else (#388): what's on the page isn't the current item, so nothing
    /// acts on it.
    public var isAway: Bool { current.map { !isShowing($0) } ?? false }
    /// The current item waits while the user is away: the way on is back to it (or to handle the
    /// page's own request, `pageItem`). One that can't be shown any more doesn't hold them up.
    public var isPaused: Bool { isAway && current.map { canNavigate(to: $0) && unreachable != $0.id } ?? false }
    /// While the item is paused, the first thing that needs the user on the goal they're looking at.
    public var pageItem: InboxItem? {
        guard isPaused, let goal = page?.goalID else { return nil }
        return offered().first { $0.id != current?.id && host.pageGoal($0) == goal }
    }
    /// Where Next returns to after the user was taken to the current item (`follow`).
    public var whereYouWere: InboxItem? {
        ahead.last { canNavigate(to: $0) && !(interrupted.contains($0.id) && isOver($0)) }.flatMap { interrupted.contains($0.id) ? $0 : nil }
    }
    /// What ended while the user was away doesn't move them on when they're back.
    private func noteAway() { if isAway, currentOutcome != nil { currentIsRevisited = true } }
    /// Which review of a request with several is on the page; nil on its discussion, or anything else.
    public func viewedReview(_ item: InboxItem) -> String? {
        guard item.hasSeveralReviews, let page, page.goalID == item.goalID, let guide = page.reviewGuideID, item.requestGuides.contains(guide) else { return nil }
        return guide
    }
    /// The review to open a request with several on: the one looked at last. Nil the first time,
    /// when it opens on the discussion, since nothing says which to start with.
    public func lastViewedReview(_ item: InboxItem) -> String? {
        lastViewed[item.id].flatMap { item.requestGuides.contains($0) ? $0 : nil }
    }
    /// The review of a request with several that Approve is for: the one on the page, unless it's
    /// approved already. (When all are, as after a review was deleted, it still completes the request.)
    private func approvableReview(_ item: InboxItem) -> String? {
        guard let guide = viewedReview(item) else { return nil }
        if isApproved(item, guide), pending?.item.id == item.id || !item.requestGuides.allSatisfy({ isApproved(item, $0) }) { return nil }
        return guide
    }
    /// Whether the item's action is still open on its host.
    public func isOpen(_ item: InboxItem) -> Bool { item.doneAction.map { host.isOpen(item, $0) } ?? false }
    /// Done (or Approve) can handle the current item.
    public var canDone: Bool {
        guard let item = current, currentOutcome == nil, item.goalID != nil, !isAway, isOpen(item) else { return false }
        return !item.hasSeveralReviews || approvableReview(item) != nil
    }
    /// Whether everything the user could still do about an item is the lead's to act on first. For
    /// a request with several reviews: each one not approved yet.
    public func waitsForLead(_ item: InboxItem) -> Bool {
        guard item.hasSeveralReviews else { return item.waitsForLead }
        let open = item.requestGuides.filter { !isApproved(item, $0) }
        return !open.isEmpty && open.allSatisfy(item.waitingGuides.contains)
    }
    private func isOver(_ item: InboxItem) -> Bool { handled[item.id] != nil || isCompleting(item.id) || isSnoozing(item) }
    /// Goals hidden from the open queue while their Snooze is being saved.
    private var snoozing: [String: Set<String>] = [:]
    private func isSnoozing(_ item: InboxItem) -> Bool {
        guard !snoozing.isEmpty else { return false }
        let key = groupKey(item)
        return snoozing.values.contains { $0.contains(key) }
    }
    /// A Done is waiting to be saved, or an answer or completion is on its way.
    private func isCompleting(_ id: String) -> Bool { (pending?.item.id == id && pending?.completes == true) || sent[id] != nil }
    /// Commands sent to a remote host whose view still shows the action.
    private struct SentAction {
        let item: InboxItem
        let requestID: String
        let outcome: Outcome
        var idleSince: Date?
    }
    private var sent: [String: SentAction] = [:]
    public nonisolated static let confirmGrace: TimeInterval = 15

    public init(host: Host, scope: Scope? = nil, now: @escaping () -> Date = Date.init) {
        self.scope = scope
        if let scope {
            var scoped = host
            func contains(_ item: InboxItem) -> Bool { scope.contains(item, goalID: host.pageGoal(item)) }
            scoped.items = { host.items().filter(contains) }
            scoped.isAvailable = { contains($0) && host.isAvailable($0) }
            self.host = scoped
        } else {
            self.host = host
        }
        self.now = now
        refresh()
        current = remaining.first
        if let current { seen[current.id] = current }
    }

    // MARK: Reading

    /// The items the user can still act on, in the order they'd come up.
    /// A goal passed over is behind the others as a whole (#399), also a request it gets later.
    private func ordered(_ items: [InboxItem]) -> [InboxItem] {
        var passedGroups: [String] = []
        for id in passed { if let key = groupKey(ofID: id) ?? items.first(where: { $0.id == id }).map(groupKey), !passedGroups.contains(key) { passedGroups.append(key) } }
        let rank = Dictionary(passedGroups.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        var groups: [String: [InboxItem]] = [:], arrival: [String] = []
        for item in visible(items) {
            let key = groupKey(item)
            if groups[key] == nil { arrival.append(key) }
            groups[key, default: []].append(item)
        }
        return (arrival.filter { rank[$0] == nil } + arrival.filter { rank[$0] != nil }.sorted { rank[$0]! < rank[$1]! }).flatMap { groups[$0] ?? [] }
    }
    /// Everything that can be opened now, in the queue's own order.
    private func offered() -> [InboxItem] {
        let shown = visible(host.items()), keys = Set(shown.map(\.id))
        return shown + kept.values.filter { !keys.contains($0.id) }.sorted { $0.date < $1.date }
    }
    /// Items that aren't waiting for an answer already given here.
    private func visible(_ items: [InboxItem]) -> [InboxItem] {
        items.filter { item in
            guard !isCompleting(item.id), !isSnoozing(item) else { return false }
            // The review in front of the user stays until they go on, whatever the lead does.
            return !waitsForLead(item) || (isInFront(item.id) && !left.contains(item.id))
        }
    }
    /// The current item, and those the user went back from and will return to.
    private func isInFront(_ id: String) -> Bool { current?.id == id || ahead.contains { $0.id == id } }
    /// Forgets a sent command once its host confirmed it (the action is gone) or went quiet.
    private func settleSent(_ items: [InboxItem]) {
        let keys = Set(items.map(\.id))
        for (id, entry) in sent {
            if !keys.contains(id) { sent[id] = nil }
            else if host.isSending(entry.item, entry.requestID) { sent[id]?.idleSince = nil }
            else if let idle = entry.idleSince { if now().timeIntervalSince(idle) > Self.confirmGrace { sent[id] = nil } }
            else { sent[id]?.idleSince = now() }
        }
    }
    public var handledItems: [(item: InboxItem, outcome: Outcome)] {
        handledOrder.compactMap { id in
            guard let item = seen[id], let outcome = handled[id], id != current?.id else { return nil }
            return (item, outcome)
        }
    }
    /// Counts in goals: open ones and visits still available in the Inbox's history. Position
    /// counts the handled or passed goals before the current one, for this pass through the queue.
    public var progress: (position: Int, total: Int)? {
        guard let current else { return nil }
        let me = groupKey(current)
        func groups(_ ids: [String]) -> Set<String> { Set(ids.compactMap(groupKey(ofID:))) }
        let open = Set((remaining + Array(kept.values)).map(groupKey))
        let prior = Set(trail.lazy.map(\.item).filter { self.canNavigate(to: $0) }.map(groupKey))
        let later = Set(ahead.lazy.filter { self.canNavigate(to: $0) }.map(groupKey))
        let pendingIDs = [pending.flatMap { $0.completes ? $0.item.id : nil }].compactMap { $0 }
        let over = groups(handledItems.map(\.item.id) + pendingIDs).union(snoozing.values.joined()).intersection(prior.union(later)).subtracting(open)
        let before = over.subtracting(later).union(groups(passed)).intersection(prior).subtracting([me])
        return (before.count + 1, open.union(over).union([me]).count)
    }
    /// Goals waiting, other than the current one.
    public var waitingCount: Int { Set(remaining.map(groupKey)).subtracting([current.map(groupKey)].compactMap { $0 }).count }

    /// A deleted review's page and row no longer exist, including in this visit's history.
    public func removeDeletedReviews(_ guideIDs: Set<String>) {
        let ids = Set((Array(seen.values) + Array(known.values)).compactMap { item in
            item.reviewGuideID.map(guideIDs.contains) == true ? item.id : nil
        })
        guard !ids.isEmpty else { return }
        if let current, ids.contains(current.id) { select(nil) }
        seen = seen.filter { !ids.contains($0.key) }
        known = known.filter { !ids.contains($0.key) }
        handled = handled.filter { !ids.contains($0.key) }
        handledOrder.removeAll(where: ids.contains)
        trail.removeAll { ids.contains($0.item.id) }
        ahead.removeAll { ids.contains($0.id) }
        lastViewed = lastViewed.filter { !ids.contains($0.key) && !guideIDs.contains($0.value) }
        refresh()
    }

    /// Re-reads the queue. Whatever was current stays current, with its outcome if it left.
    public func refresh() {
        defer { interrupted.formIntersection(ahead.map(\.id)); noteAway() }
        if let pending, !host.isOpen(pending.item, pending.action) {
            // Replied to, completed or taken back elsewhere: that's the only outcome.
            finishPendingElsewhere(pending)
        }
        dropLostApprovals()
        let items = host.items()
        followEdits(items)
        settleSent(items)
        noteRows(items)
        let shown = visible(items), keys = Set(shown.map(\.id))
        // Back in the queue: it's the user's again.
        left.subtract(keys)
        // A review in front of the user, kept after it left the queue, isn't handled yet.
        kept = [:]
        for item in ahead + [current].compactMap({ $0 }) where !keys.contains(item.id) && !left.contains(item.id) && !isCompleting(item.id) && !isSnoozing(item) {
            kept[item.id] = host.held(item, baseline(item))
        }
        let held = current.flatMap { kept[$0.id] }
        for (id, item) in seen where !keys.contains(id) && handled[id] == nil && !isCompleting(id) && kept[id] == nil && !isSnoozing(item) {
            handled[id] = outcome(item, in: items); handledOrder.append(id)
        }
        passed.removeAll { !keys.contains($0) }
        // Who closed a remote goal can show a moment after that it's closed.
        for (id, outcome) in handled where outcome == .closed { if let item = seen[id] { handled[id] = host.outcome(item, baseline(item)) } }
        for id in handledOrder where keys.contains(id) {
            // It's back: the lead asked again, or a Done was undone.
            handled[id] = nil
            if let item = shown.first(where: { $0.id == id }) { baselines[baselineKey(item)] = host.humanEntry(item) }
        }
        handledOrder.removeAll { handled[$0] == nil }
        remaining = ordered(items)
        for item in remaining {
            if seen[item.id] == nil { seen[item.id] = item }
            let key = baselineKey(item)
            if baselines[key] == nil { baselines[key] = .some(host.humanEntry(item)) }
        }
        guard let current else { return }
        if isSnoozing(current) {
            currentOutcome = .snoozed
        } else if let held {
            if held != current { self.current = held; seen[held.id] = held }
            currentOutcome = nil; currentIsRevisited = false
        } else if keys.contains(current.id) {
            if let open = items.first(where: { $0.id == current.id }) { if open != current { self.current = open }; seen[open.id] = open }
            currentOutcome = nil; currentIsRevisited = false
        } else if isCompleting(current.id) {
            currentOutcome = sent[current.id]?.outcome ?? .done
        } else {
            currentOutcome = outcome(current, in: items)
        }
    }
    /// What became of an item that isn't offered. Only the session knows which reviews of a request
    /// with several are approved, so whether the rest wait for the lead.
    private func outcome(_ item: InboxItem, in items: [InboxItem]) -> Outcome {
        if item.hasSeveralReviews, let now = items.first(where: { $0.id == item.id }), waitsForLead(now) { return .parked }
        return host.outcome(item, baseline(item))
    }

    /// An action the user rewrote in place is the same request, wherever it is in their session. So
    /// is one that links a different number of reviews now (one was deleted, or the text changed).
    private func followEdits(_ items: [InboxItem]) {
        let keys = Set(items.map(\.id))
        for (id, old) in seen where !keys.contains(id) && (handled[id] == nil || id == current?.id) && !isCompleting(id) {
            guard let request = old.doneAction, let new = items.first(where: { candidate in
                candidate.goalID == old.goalID && candidate.hostID == old.hostID && candidate.doneAction.map { $0 == request || $0 == host.edited(old) } ?? false
            }) else { continue }
            seen[id] = nil; seen[new.id] = new
            renamed[id] = new.id
            renamed[new.id] = nil
            if let guide = lastViewed.removeValue(forKey: id) { lastViewed[new.id] = guide }
            for (key, order) in rowOrder where order.contains(id) { rowOrder[key] = order.filter { $0 != new.id }.map { $0 == id ? new.id : $0 } }
            for (key, row) in lastRow where row == id { lastRow[key] = new.id }
            handled[id] = nil; handledOrder.removeAll { $0 == id }
            passed = passed.map { $0 == id ? new.id : $0 }
            trail = trail.map { ($0.item.id == id ? new : $0.item, $0.passed.map { $0 == id ? new.id : $0 }) }
            ahead = ahead.map { $0.id == id ? new : $0 }
            if interrupted.remove(id) != nil { interrupted.insert(new.id) }
            takenFrom = Dictionary(takenFrom.map { ($0 == id ? new.id : $0, $1 == id ? new.id : $1) }, uniquingKeysWith: { $1 })
            if current?.id == id { select(new) }
        }
    }

    // MARK: Acting

    /// Goes to the next thing. A current item that's still open is passed over to the end of
    /// the queue; a review the lead has something to act on in is parked until it does; one
    /// that's handled simply leaves. After `previous` it goes forward again to the one the user
    /// came back from, and after `follow` back to where they were. While the item is paused it
    /// only goes back to it, which the app opens. Nothing left to go to returns false.
    @discardableResult public func next() -> Bool { isPaused || goOn(toOpen: false) }
    /// Whether the user ended the current item themselves, in front of them, in a way that leaves
    /// nothing to stay for: answered, done from the goal's page, or its goal snoozed or marked done.
    /// The window goes on by itself then (`goOn`). Not after a reply, nor from a review unless its
    /// whole goal is over, nor when the lead closed it or took it back, nor from one gone back to.
    public var currentIsFinished: Bool {
        guard let current, let currentOutcome, !currentIsRevisited else { return false }
        switch currentOutcome {
        case .answered, .snoozed, .goalDone, .dismissed: return true
        case .done: return !current.isReview
        case .replied, .parked, .read, .closed: return false
        }
    }
    /// The same after the item was finished (`currentIsFinished`): also forward again, but only to
    /// something that's still open. Not while the user is away: the page is theirs.
    @discardableResult public func goOn() -> Bool { !isAway && goOn(toOpen: true) }
    private func goOn(toOpen: Bool) -> Bool {
        // What the user finished leaves the goal's other open requests in front of them (#399).
        if toOpen, let current, let row = nextOpenRow(after: current) { select(row); refresh(); return true }
        let open = current.map { item in remaining.contains { $0.id == item.id } && currentOutcome == nil && !waitsForLead(item) } ?? false
        let key = current.map(groupKey)
        // Next passes over the whole goal: its other open requests go with it.
        let others = current.map { item in remaining.filter { $0.id != item.id && groupKey($0) == key && isOpenRow($0) } } ?? []
        if let current {
            trail.append((current, passed))
            passed.removeAll { id in id == current.id || others.contains { $0.id == id } }
            if open { passed.append(current.id) } else { left.insert(current.id) }
            passed += others.map(\.id)
        }
        remaining = ordered(host.items())
        guard let target = takeAhead(toOpen: toOpen) ?? remaining.first(where: { groupKey($0) != key }) else {
            // Nothing else: a goal with something open stays, anything else leaves the window empty.
            if open { trail.removeLast() }
            else if let row = others.first { trail.removeLast(); select(row); refresh() }
            else { select(nil); refresh() }
            return false
        }
        // Around again: everything has been looked at once, so the numbering starts over.
        if passed.contains(where: { groupKey(ofID: $0) == groupKey(target) }) { passed.removeAll() }
        select(entering(target, toOpen: toOpen))
        refresh()
        return true
    }
    /// The item to go forward to: the one the user last came back from, or with `toOpen` the
    /// nearest that isn't over, if one isn't. What's between, and what can't be shown any more,
    /// is behind them then.
    private func takeAhead(toOpen: Bool) -> InboxItem? {
        // What the user was taken from is gone back to only if it's still theirs.
        func skips(_ item: InboxItem) -> Bool {
            !canNavigate(to: item) || (isOver(item) && groupIsOver(item) && (toOpen || interrupted.contains(item.id)))
        }
        guard let target = ahead.indices.last(where: { !skips(ahead[$0]) }) else {
            trail += ahead.reversed().map { ($0, passed) }
            ahead.removeAll()
            return nil
        }
        let item = ahead[target]
        trail += ahead[(target + 1)...].reversed().map { ($0, passed) }
        ahead.removeSubrange(target...)
        return item
    }
    /// Something looked at before can be gone back to.
    public var canGoBack: Bool { isPaused || takenFromItem != nil || previousIndex != nil }
    private var previousIndex: Int? { trail.lastIndex { canNavigate(to: $0.item) && !isCurrentGoal($0.item) } }
    private func canNavigate(to item: InboxItem) -> Bool { host.isAvailable(item) && !host.isGoalDone(item) }
    private func isCurrentGoal(_ item: InboxItem) -> Bool { current.map { groupKey($0) == groupKey(item) } ?? false }
    /// What was in front of the user when they were taken to the current item.
    private var takenFromItem: InboxItem? { ahead.last(where: { canNavigate(to: $0) }).flatMap { interrupted.contains($0.id) ? $0 : nil } }
    /// Goes back to what was in front of the user before, without changing anything: one that's
    /// still open isn't passed over any more, and one that's handled shows what became of it.
    /// A completed or missing goal is skipped. False when there's nothing to go back to.
    @discardableResult public func previous() -> Bool {
        if isPaused { return true }
        if let item = takenFromItem {
            if let current { ahead.append(current) }
            passed.removeAll { $0 == item.id }
            select(item)
            refresh()
            return true
        }
        guard let index = previousIndex else { return false }
        rewind(to: index)
        return true
    }

    // MARK: Going to another item (#388)

    /// Takes the user to another item that's offered, from a notification or the page they went to.
    /// What was in front of them isn't passed over, parked or handled: it's next, also when they're
    /// taken on from there (the latest first). One that's over is behind them, as with Next.
    /// True when it's in front now, also when it was already.
    @discardableResult public func follow(_ item: InboxItem) -> Bool {
        if current?.id == item.id { return true }
        guard let item = offered().first(where: { $0.id == item.id }) else { return false }
        // On the goal in front of the user it's only another of its rows (#399).
        if isCurrentGoal(item) { select(item); refresh(); return true }
        if let current {
            if currentOutcome == nil { setAside(current, for: item) }
            else { trail.append((current, passed)); left.insert(current.id) }
        }
        let key = groupKey(item)
        passed.removeAll { groupKey(ofID: $0) == key }
        select(item)
        refresh()
        return true
    }
    /// The same for a goal: the item `match` picks from the goal's, else the current one if it's the
    /// goal's and open, else its first in the queue. False when nothing there needs the user.
    @discardableResult public func follow(goalID: String, match: ([InboxItem]) -> InboxItem? = { _ in nil }) -> Bool {
        refresh()
        let items = offered().filter { host.pageGoal($0) == goalID }
        let mine = currentOutcome == nil ? items.first { $0.id == current?.id } : nil
        guard let item = match(items) ?? mine ?? items.first else { return false }
        return follow(item)
    }
    private func setAside(_ item: InboxItem, for target: InboxItem) {
        ahead.append(item); interrupted.insert(item.id)
        takenFrom[target.id] = item.id
    }

    /// A page-history entry can still show this item, even if it has since been handled.
    public func canRevisit(_ item: InboxItem) -> Bool { host.isAvailable(item) }

    /// Page history restores the card at that place without passing over, parking or
    /// completing the one being left. Done and its timer belong to the live session.
    public func revisit(_ item: InboxItem?, forward: Bool) {
        if let item, !canRevisit(item) { return }
        let item = item.map(followed)
        if current?.id == item?.id {
            if currentOutcome != nil { currentIsRevisited = true }
            return
        }
        // Another row of the same goal (#399): nothing else moves.
        if let item, isCurrentGoal(item) { select(item); refresh(); return }
        if forward, let item, let current, takenFrom[item.id] == current.id, currentOutcome == nil {
            // Taken there again, from the same item.
            setAside(current, for: item)
            passed.removeAll { $0 == item.id }
            select(item)
            refresh()
            return
        }
        if !forward, let index = trail.lastIndex(where: { $0.item.id == item?.id }) {
            rewind(to: index)
            return
        }
        if forward {
            if let current { trail.append((current, passed)) }
            if let index = ahead.lastIndex(where: { $0.id == item?.id }) {
                trail += ahead[(index + 1)...].reversed().map { ($0, passed) }
                ahead.removeSubrange(index...)
            }
        } else if let current {
            ahead.append(current)
        }
        passed.removeAll { $0 == item?.id }
        select(item)
        refresh()
    }

    private func rewind(to index: Int) {
        if let current { ahead.append(current) }
        ahead += trail[(index + 1)...].reversed().map(\.item)
        let step = trail[index]
        trail.removeSubrange(index...)
        let key = groupKey(step.item)
        passed = step.passed.filter { $0 != step.item.id && groupKey(ofID: $0) != key }
        select(step.item)
        refresh()
    }
    private func select(_ item: InboxItem?) {
        current = item; currentOutcome = nil; currentIsRevisited = false
        keptFromLastVisit = false
        guard let item else { return }
        trail.removeAll { $0.item.id == item.id }; ahead.removeAll { $0.id == item.id }; interrupted.remove(item.id)
        currentIsRevisited = isOver(item)
        seen[item.id] = item
        lastRow[groupKey(item)] = item.id
    }
    /// Completes the current item's action, with a moment to undo it, and goes on. For a request
    /// with several reviews it approves the one on the page and stays; the last approval completes
    /// the request. False when it can't be (nothing to complete, or it's no longer open).
    @discardableResult public func done() -> Bool {
        guard canDone, let item = current, let action = item.doneAction, let goalID = item.goalID else { return false }
        let guide = item.hasSeveralReviews ? approvableReview(item) : item.reviewGuideID
        // One at a time: the one before is saved now, so it can't be lost or run twice.
        flush()
        var completes = true
        if let guide, let key = approvalKey(item), let mark = host.reviewMark(item, guide) {
            approvals[key, default: Approvals(item: item, baseline: baseline(item))].marks[guide] = mark
            completes = item.requestGuides.allSatisfy { isApproved(item, $0) }
        }
        pending = PendingDone(item: item, goalID: goalID, action: action, requestID: UUID().uuidString, completes: completes, guideID: guide)
        passed.removeAll { $0 == item.id }
        cancelPending = host.schedule(Self.undoDelay) { [weak self] in self?.flush() }
        guard completes else { refresh(); return true }
        advance(after: item)
        return true
    }
    /// Sends a fixed answer as a normal reply and advances to the next request.
    @discardableResult public func answer(_ reply: String) -> Bool {
        guard canDone, let item = current, case .action = item.kind, !reply.isEmpty else { return false }
        let requestID = UUID().uuidString
        do {
            try host.answer(item, reply, requestID)
        } catch {
            notice = "Couldn't send your answer: " + error.localizedDescription
            refresh()
            return false
        }
        if item.hostID != nil { sent[item.id] = SentAction(item: item, requestID: requestID, outcome: .replied) }
        record(item, .replied)
        passed.removeAll { $0 == item.id }
        advance(after: item)
        return true
    }

    public typealias SnoozeCompletion = @MainActor (Result<Void, Error>) -> Void
    /// Leaves the whole goal before asking its host to save Snooze. A refusal puts all still-open
    /// requests back in the queue, wherever the user has moved meanwhile.
    @discardableResult public func snooze(_ item: InboxItem, descendantGoalIDs: [String] = [],
                                          save: @escaping @MainActor (@escaping SnoozeCompletion) -> Void,
                                          reportFailure: (@MainActor (String) -> Void)? = nil) -> Bool {
        guard isCurrentGoal(item), !isAway, host.pageGoal(item) != nil, canNavigate(to: item) else { return false }
        if isSnoozing(item) { return true }
        let key = groupKey(item)
        snoozing[key] = Set(descendantGoalIDs.map { goalGroupKey($0, hostID: item.hostID) }).union([key])
        refresh()
        _ = goOn(toOpen: true)
        _ = host.schedule(0) { [weak self] in
            save { [weak self] result in
                self?.snoozing[key] = nil
                self?.refresh()
                if case .failure(let error) = result {
                    let message = "Couldn't snooze the goal: " + error.localizedDescription
                    if let reportFailure { reportFailure(message) } else { self?.notice = message }
                }
            }
        }
        return true
    }

    private func advance(after item: InboxItem) {
        left.insert(item.id)
        remaining = ordered(host.items())
        // Stay on the goal until none of its requests are open.
        if let row = nextOpenRow(after: item) { select(row); refresh(); return }
        trail.append((item, passed))
        let target = takeAhead(toOpen: true) ?? remaining.first { groupKey($0) != groupKey(item) }
        select(target.map { entering($0) })
        refresh()
    }
    /// Takes back a Done that hasn't been saved.
    @discardableResult public func undo() -> Bool {
        guard let pending else { return false }
        cancelPending?(); cancelPending = nil
        self.pending = nil
        withdrawApproval(pending)
        // An approval in front of the user: only its mark goes.
        if !pending.completes, current?.id == pending.item.id { refresh(); return true }
        if let guide = pending.guideID { lastViewed[pending.item.id] = guide }
        left.remove(pending.item.id)
        // Back to it, as `previous` goes back: on the goal in front of the user nothing else moves (#399).
        let key = groupKey(pending.item)
        if isCurrentGoal(pending.item) {
            // Another row of the goal in front of the user: only the choice changes.
        } else if let index = trail.lastIndex(where: { groupKey($0.item) == key }) {
            if let current { ahead.append(current) }
            ahead += trail[(index + 1)...].reversed().map(\.item)
            passed = trail[index].passed
            trail.removeSubrange(index...)
        } else if let index = ahead.lastIndex(where: { groupKey($0) == key }) {
            // Forward to it: what's still open on the way is passed over, as Next does.
            for item in [current].compactMap({ $0 }) + ahead[(index + 1)...].reversed() {
                trail.append((item, passed))
                if handled[item.id] == nil { passed.append(item.id) }
            }
            ahead.removeSubrange(index...)
        }
        select(pending.item)
        refresh()
        return true
    }
    /// Saves a waiting Done now: at the end of its delay, before another Done, when leaving
    /// Inbox mode or quitting. It's cleared before it's sent, so it can't be sent twice, and an
    /// action that's no longer open, or whose approved reviews changed, is left as it is.
    public func flush() {
        guard let pending else { return }
        cancelPending?(); cancelPending = nil
        guard host.isOpen(pending.item, pending.action) else { finishPendingElsewhere(pending); refresh(); return }
        self.pending = nil
        // The reviews its request links now.
        let item = host.items().first { $0.id == pending.item.id } ?? pending.item
        let guides = pending.guideID == nil ? [] : pending.completes ? item.requestGuides : [pending.guideID!]
        let changed = guides.filter { !isApproved(item, $0) }
        guard changed.isEmpty else {
            if let key = approvalKey(item) { for guide in changed { approvals[key]?.marks[guide] = nil } }
            notice = pending.completes ? "A review changed after you approved it, so its request isn't done. It's back in the Inbox."
                : "A review changed after you approved it, so that approval doesn't count."
            refresh(); return
        }
        guard pending.completes else { refresh(); return }
        do {
            try host.complete(pending)
            if item.hostID != nil { sent[item.id] = SentAction(item: item, requestID: pending.requestID, outcome: .done) }
            record(item, .done)
            if let key = approvalKey(pending.item) { approvals[key] = nil }
        } catch {
            withdrawApproval(pending)
            notice = "Couldn't mark it done: " + error.localizedDescription
        }
        refresh()
    }
    private func record(_ item: InboxItem, _ outcome: Outcome) {
        handled[item.id] = outcome
        if !handledOrder.contains(item.id) { handledOrder.append(item.id) }
        seen[item.id] = seen[item.id] ?? item
    }
    private func withdrawApproval(_ pending: PendingDone) {
        guard let key = approvalKey(pending.item), let guide = pending.guideID else { return }
        approvals[key]?.marks[guide] = nil
        if approvals[key]?.marks.isEmpty == true { approvals[key] = nil }
    }
    /// The pending Done's action is gone before it was saved: replied to or done by the user,
    /// or taken back or reworded by the lead (which is a new request). The user is told unless
    /// they ended it themselves.
    private func finishPendingElsewhere(_ pending: PendingDone) {
        cancelPending?(); cancelPending = nil
        self.pending = nil
        if let key = approvalKey(pending.item) { approvals[key] = nil }
        let before = baseline(pending.item)
        if !host.userEnded(pending.item, before) {
            notice = pending.completes ? "That request changed before your Done was saved, so it wasn't marked done."
                : "A request changed before you'd approved all of its reviews, so what you approved wasn't counted."
        }
        // Taking it off the list here lets a request that's back (reworded) show again at once. An
        // approval left its request in front of the user, where `refresh` sees what became of it.
        if pending.completes { record(pending.item, host.outcome(pending.item, before)) }
    }
    /// Approvals of some of a request's reviews end with the request.
    private func dropLostApprovals() {
        for (key, entry) in approvals where !host.isOpen(entry.item, entry.item.doneAction ?? "") {
            approvals[key] = nil
            if !host.userEnded(entry.item, entry.baseline) { notice = "A request changed before you'd approved all of its reviews, so what you approved wasn't counted." }
        }
    }
    /// Leaves Inbox mode: anything pending is saved.
    public func exit() { flush() }

    // MARK: Leaving and coming back (#398)

    /// The window came back to Inbox mode where the user had left it, and they haven't moved since:
    /// the card says so and offers to start over.
    @Published public private(set) var keptFromLastVisit = false
    /// How many goals were passed over and come later.
    public var passedOverCount: Int { Set(passed.compactMap(groupKey(ofID:))).subtracting([current.map(groupKey)].compactMap { $0 }).count }
    /// Inbox mode again in the window that left it (#398), after `exit`: the same item, the ones
    /// passed over still later, Previous, what was handled and approvals that still hold. One that
    /// was answered meanwhile shows what became of it. Completed or missing goals and goals with
    /// every request withdrawn are skipped; an empty window takes up what came meanwhile.
    public func reenter() {
        let saved = current
        let kept = !trail.isEmpty || !passed.isEmpty || !handledOrder.isEmpty || !ahead.isEmpty
        unreachable = nil
        refresh()
        if let current, !canNavigate(to: current) || requestsWereWithdrawn(from: saved ?? current) {
            _ = goOn(toOpen: true)
            keptFromLastVisit = false
            return
        } else if current == nil {
            remaining = ordered(host.items())
            if let first = remaining.first { select(first); refresh() }
        } else if currentOutcome != nil {
            // The user wasn't there: nothing moves on from it by itself.
            currentIsRevisited = true
        }
        keptFromLastVisit = kept && current != nil
    }

    private func requestsWereWithdrawn(from item: InboxItem) -> Bool {
        guard host.pageGoal(item) != nil else { return false }
        let key = groupKey(item)
        guard !known.values.contains(where: { groupKey($0) == key }) else { return false }
        if currentOutcome == .closed { return true }
        // A linked review can outlive its request. Check the request we had before refresh
        // replaced the row with a review kept open for reading.
        guard kept[item.id] != nil, let action = item.doneAction else { return false }
        return !host.isOpen(item, action)
    }
}
