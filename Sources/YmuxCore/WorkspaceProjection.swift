import Foundation
import Observation
#if canImport(Combine)
import Combine
#endif

/// What the sidebar shows for one goal, computed once per change (#121).
public struct GoalSummary: Equatable, Identifiable {
    public let id: String
    public let title: String
    public let detail: String
    public let parentID: String?
    public let status: String
    public let viewStatus: String
    public let phase: GoalPhase
    public let needsYouCount: Int
    /// How long the goal has waited for you: 0 under an hour, 1 under a day, 2 after
    /// that (`Coordinator.needsYouShade`); 0 when nothing needs you.
    public let needsYouShade: Int
    /// When the goal's oldest open request arrived; nil when nothing needs you.
    public let waitingSince: Date?
    public let running: Bool
    public let attentionNote: String?
    public let icon: ProjectIcon
    public let projectIDs: [String]
    public let nextCheck: Date?
    public let finishedAt: Date
    /// For the goal menu.
    public let hasLead: Bool
    public let automaticOwner: Bool
    public let reviewSending: Bool
    public let hasCatalogProject: Bool
    /// An agent posted since the user last looked at the goal's discussion (#200). Only the
    /// discussion's posts: each review's replies and versions mark its own row (#309).
    public let unseenUpdate: Bool
    /// The user put the goal itself in a sidebar group (#373; Starred before it, #214).
    public let grouped: Bool
    /// The goal, or its top-level goal, runs in the background (#279).
    public let background: Bool
    /// A background goal's agents, or its subgoals', are at work or about to be: in a turn,
    /// with background tasks, or with work ymux hasn't handed them yet (`goalIsBusy`, #284).
    /// Only background goals use it, so it's false for the others. It shows the running
    /// indicator and counts in Background's header; it doesn't move the goal (#295).
    public let busy: Bool
    /// Why a top-level background goal left Background (#295): its problems' reasons, one per
    /// line (`Goal.backgroundProblems`); nil when it has none.
    public let backgroundProblem: String?
    /// Its lead closed it in the background without it ever needing the user (#295): listed
    /// in Background's closed runs instead of Done.
    public let closedInBackground: Bool
    /// The goal is moving to or from another host, or moved away (#307).
    public let move: GoalMoveMark?
}

public extension GoalSummary {
    /// Whether the goal's icon shows an agent at work. Agents can be working while other
    /// requests still wait for you (#119); a waiting or snoozed goal keeps its own state. A
    /// background goal shows it whenever its agents are busy (#295): in Background that's
    /// the only sign it's at work.
    var showsRunning: Bool { phase == .working || (phase == .needsYou && running) || (busy && status != "done") }
    /// Whether the row's right edge shows an unread dot. The count badge takes that
    /// place when a request needs you (#249).
    /// A background goal shows none while it's in Background or done (#279): it's one the
    /// user isn't meant to have to look at. It does once it needs them or has a problem.
    var showsUnreadDot: Bool { unseenUpdate && phase != .needsYou && !quietInBackground }
    /// A background goal that doesn't need the user, has no problem and isn't in a group
    /// (#373), working or not (#295): the one Background lists (open) or its closed runs and Done (done).
    var quietInBackground: Bool { background && !grouped && phase != .needsYou && backgroundProblem == nil }
    /// A background goal shown outside Background, or done, says so with a mark (#279): it
    /// needs you, has a problem, or is done.
    var showsBackgroundMark: Bool { background && (status == "done" || phase == .needsYou || backgroundProblem != nil) }
    /// The marks at the row's right edge and their columns.
    var sidebarMarks: SidebarMarks {
        let status: SidebarMarks.Status = phase == .needsYou ? .count : showsUnreadDot ? .dot : phase == .waiting ? .clock : .none
        return SidebarMarks(status: status, warning: phase == .needsYou ? nil : backgroundProblem ?? attentionNote,
                            clockBeside: phase == .waiting && status == .dot)
    }
}

/// The marks at a sidebar row's right edge, in columns counted from the edge, so each kind lines
/// up down the sidebar without a row giving its title width to a mark it doesn't show (#312).
/// - Column 0, the status column, has the row's one status mark: the needs-you count, else the
///   unread dot, else a waiting goal's clock. Counts and dots center on one x, and so does a clock
///   that's alone, as in v0.204.0. A review row's dot is there too.
/// - Column 1 has the warning. A row with a warning keeps column 0 even when it's empty, so all
///   warnings line up. A row without one reserves nothing for it.
/// - A waiting goal with an unread dot keeps its clock just left of the dot, as in v0.204.0, so
///   it's in column 1, or column 2 when the row also has a warning.
/// A row with a count never has a warning or a clock: needing you is its whole state.
public struct SidebarMarks: Equatable {
    public enum Status: Equatable { case none, count, dot, clock }
    public var status: Status
    /// The warning's text (`GoalSummary.backgroundProblem`, else `attentionNote`).
    public var warning: String?
    /// A clock beside the dot, left of the status column (and of the warning).
    public var clockBeside: Bool
    /// How many columns the row takes from the edge: the status column (kept, even when empty,
    /// if a mark is left of it), then one per mark left of it.
    public var columns: Int {
        let left = (warning != nil ? 1 : 0) + (clockBeside ? 1 : 0)
        return left > 0 ? 1 + left : (status == .none ? 0 : 1)
    }
    /// The column the warning is in; nil without one.
    public var warningColumn: Int? { warning == nil ? nil : 1 }
    /// The column of the row's clock; nil without one.
    public var clockColumn: Int? { status == .clock ? 0 : clockBeside ? (warning == nil ? 1 : 2) : nil }
}

/// What decides where a goal appears in the sidebar: its section, order, nesting
/// and whether a filter matches. The sidebar's list depends only on these, and
/// each row reads the rest of its goal from a `GoalCell`, so a changed request
/// count or running state redraws one row instead of rebuilding the list (#121).
public struct GoalPlacement: Equatable, Identifiable {
    public let id: String
    public let title: String
    public let detail: String
    public let parentID: String?
    public let status: String
    public let viewStatus: String
    public let phase: GoalPhase
    /// When a done goal finished, for the Done section's order; `distantPast` for an open
    /// goal. A summary's `finishedAt` is its `updatedAt` until it's done, so carrying that
    /// here changed the placements (and re-diffed the whole sidebar list) on every post.
    public let finishedAt: Date
    public let projectIDs: [String]
    /// Goals in a group are in its section (#373).
    public let grouped: Bool
    /// Background goals have theirs too (#279).
    public let background: Bool
    /// A background goal's agents are busy (#284): Background's header counts it (#295). Always
    /// false for other goals, so their running state doesn't change the sidebar's list.
    public let busy: Bool
    /// A top-level background goal has a problem, so it isn't in Background (#295).
    public let problem: Bool
    /// Listed in Background's closed runs instead of Done (#295).
    public let closedInBackground: Bool
    /// A moved stub or an arriving copy (#307): another host's copy of the goal, if one shows it,
    /// is the one the sidebar lists (`MergedSidebar.owned`).
    public let yields: Bool
    init(_ summary: GoalSummary) {
        id = summary.id; title = summary.title; detail = summary.detail; parentID = summary.parentID; status = summary.status
        viewStatus = summary.viewStatus; phase = summary.phase; finishedAt = summary.status == "done" ? summary.finishedAt : .distantPast; projectIDs = summary.projectIDs
        grouped = summary.grouped; background = summary.background; busy = summary.busy
        problem = summary.backgroundProblem != nil; closedInBackground = summary.closedInBackground
        yields = summary.move.map { $0.stage != .leaving } ?? false
    }
}

/// A review listed under its goal in the sidebar (#309): one guide, by its ID. A review marked
/// done or hidden (#323) isn't one; neither is a done goal's.
public struct SidebarReview: Equatable, Identifiable, Sendable {
    /// The guide's ID.
    public let id: String
    public let goalID: String
    /// The review's name (`ReviewGuide.name`, #320): the reviewer's, else the repository's name
    /// (#326) and the lead's title or an automatic one.
    public let title: String
    /// The checkout's folder name, and the branch of the guide's latest version (`ReviewGuide.checkout`).
    public let checkout: String
    public let worktree: String
    /// Someone else's pull request under review (#195), its number.
    public let pullRequest: Int?
    /// An agent replied in one of its threads, or the lead saved a version, since the user
    /// last looked at it.
    public let unseen: Bool
    /// The reviewer named it themselves (#320), so the row's menu offers Reset Name.
    public let renamed: Bool
    public init(id: String, goalID: String, title: String, checkout: String, worktree: String, pullRequest: Int?, unseen: Bool, renamed: Bool = false) {
        self.id = id; self.goalID = goalID; self.title = title; self.checkout = checkout; self.worktree = worktree; self.pullRequest = pullRequest; self.unseen = unseen; self.renamed = renamed
    }
    /// The open goal's listed reviews, in its presentation order; none for a done goal.
    /// Every projection rebuild lists them, so it reads the guides in place rather than copying
    /// each guide and its latest version.
    public static func list(_ goal: Goal) -> [SidebarReview] {
        guard goal.status != "done" else { return [] }
        let guides = goal.orderedReviewGuides
        guard !guides.isEmpty else { return [] }
        // A goal-only mark from a host before #309 needs the guides' replies (`reviewUnseenAt`).
        let legacy = goal.unseenReplyAt != nil && !guides.contains { $0.unseenAt != nil }
        var listed: [SidebarReview] = []
        listed.reserveCapacity(guides.count)
        for i in guides.indices where guides[i].isListed {
            let count = guides[i].versions.count
            let branch = count == 0 ? nil : guides[i].versions[count - 1].branch
            let title = guides[i].userTitle ?? ReviewGuide.automaticName(title: guides[i].title, firstStep: count == 0 ? nil : guides[i].versions[count - 1].steps.first?.title,
                                                                         worktree: guides[i].worktree, branch: branch, repository: guides[i].repository)
            listed.append(SidebarReview(id: guides[i].id, goalID: goal.id, title: title, checkout: ReviewGuide.checkout(worktree: guides[i].worktree, branch: branch),
                                        worktree: guides[i].worktree, pullRequest: guides[i].pullRequest?.number,
                                        unseen: guides[i].unseenAt != nil || (legacy && goal.reviewUnseenAt(guides[i]) != nil), renamed: guides[i].userTitle != nil))
        }
        return listed
    }
}

/// One goal's current summary, observed by its sidebar row alone.
@Observable @MainActor public final class GoalCell {
    public fileprivate(set) var summary: GoalSummary
    init(_ summary: GoalSummary) { self.summary = summary }
}

/// A read-only projection of the coordinator's state for the goal-centred UI
/// (#121). Core keeps `Coordinator.state` as the single source of truth and
/// performs every change and undo on it; this only derives what views display.
///
/// Any published change to the coordinator marks the projection stale. It is
/// rebuilt from the coordinator in one synchronous step on the main actor
/// before the next screen update, and each property is assigned only when its
/// value changed, so views observing it update only for real differences and
/// never see a partly applied change. Actions must read the coordinator, never
/// the projection.
@Observable @MainActor public final class WorkspaceProjection {
    public private(set) var goals: [String: GoalSummary] = [:]
    /// Where each goal sits; see `GoalPlacement`.
    public private(set) var placements: [String: GoalPlacement] = [:]
    /// Per-goal summaries for sidebar rows. Goals are added and removed together
    /// with `placements`, so a goal there always has a cell.
    @ObservationIgnored private var cells: [String: GoalCell] = [:]
    public func cell(_ id: String) -> GoalCell? { cells[id] }
    /// Whether status grouping shows this goal in a group (#373; Starred before, #214): an
    /// open goal in a group, or shown under an ancestor in one, so a family stays together.
    /// Its status changes then don't move it between Needs you, Working and Waiting.
    public func inGroup(_ id: String) -> Bool { inGroup(id, ignoringMembershipOf: nil) }

    func inGroup(_ id: String, ignoringMembershipOf ignored: String?) -> Bool {
        guard let goal = placements[id], goal.status != "done", goal.viewStatus != "snoozed" else { return false }
        var current: GoalPlacement? = goal, seen: Set<String> = []
        while let g = current, seen.insert(g.id).inserted {
            if g.id != ignored && g.grouped { return true }
            current = g.parentID.flatMap { placements[$0] }
        }
        return false
    }
    /// The group this host's own groups show the goal in (#373), like `inGroup`: nil for a
    /// done or snoozed goal, and for one in no group. This Mac's goals only (the phone's).
    public func shownGroupID(_ id: String) -> String? {
        guard inGroup(id) else { return nil }
        return GoalGroups.shownGroup(of: id, membership: GoalGroups.membership(groups), key: { $0 }, parent: { self.placements[$0]?.parentID })
    }
    /// Whether the sidebar lists this goal in Background (#279): an open goal whose family
    /// runs in the background, while it works or not (#295), until it needs you or has a
    /// problem (`Goal.backgroundProblems`); it goes back once that's resolved. The top-level
    /// goal's phase and problems cover its subgoals, so a family moves together. Goals in a
    /// group stay in it.
    public func inBackground(_ id: String) -> Bool { inBackground(id, ignoringMembershipOf: nil) }

    func inBackground(_ id: String, ignoringMembershipOf ignored: String?) -> Bool {
        guard let goal = placements[id], goal.background, goal.status != "done", goal.viewStatus != "snoozed",
              !inGroup(id, ignoringMembershipOf: ignored) else { return false }
        var root = goal, seen: Set<String> = [goal.id]
        while let parent = root.parentID.flatMap({ placements[$0] }), seen.insert(parent.id).inserted { root = parent }
        return root.phase != .needsYou && !root.problem
    }
    /// Goals that need you, in the order the sidebar's status grouping shows them:
    /// the groups in their order (#373), then Needs you, each as its outline shows them (a goal, then its
    /// subgoals). ⇧⌘J goes down this list.
    public var needsYouRows: [String] {
        let open = order.filter { placements[$0].map { $0.status != "done" && $0.viewStatus != "snoozed" } ?? false }
        func outline(_ ids: [String], roots keep: (String) -> Bool) -> [String] {
            let members = Set(ids)
            var rows: [String] = [], seen = Set<String>()
            func visit(_ id: String) {
                guard seen.insert(id).inserted else { return }
                rows.append(id)
                for kid in children[id] ?? [] where members.contains(kid) { visit(kid) }
            }
            for id in ids where placements[id]?.parentID.map({ !members.contains($0) }) ?? true { if keep(id) { visit(id) } }
            return rows
        }
        let membership = GoalGroups.membership(groups)
        let shown = Dictionary(open.compactMap { id in GoalGroups.shownGroup(of: id, membership: membership, key: { $0 }, parent: { self.placements[$0]?.parentID }).map { (id, $0) } }, uniquingKeysWith: { a, _ in a })
        let grouped = groups.flatMap { group in outline(open.filter { shown[$0] == group.id && inGroup($0) }) { _ in true } }
        // As `MergedSidebar.statusSections`: a goal marked grouped whose group isn't known here is with the rest.
        let rest = open.filter { !(inGroup($0) && shown[$0] != nil) }
        return (grouped + outline(rest) { placements[$0]?.phase == .needsYou })
            .filter { placements[$0]?.phase == .needsYou }
    }
    /// Goal IDs in sidebar order.
    public private(set) var order: [String] = []
    /// The host's saved `goalOrder`. On this Mac it's the sidebar order of every host's
    /// goals (`SidebarOrder`, #278), so the merged sidebar redraws when a remote goal moves.
    public private(set) var savedOrder: [String] = []
    /// The host's sidebar groups (#373). On this Mac they hold every host's goals by
    /// `SidebarOrder` key; a remote host's own are never used.
    public private(set) var groups: [GoalGroup] = []
    public private(set) var children: [String: [String]] = [:]
    /// Each open goal's listed reviews (#309), by goal ID; goals without any are left out.
    public private(set) var reviews: [String: [SidebarReview]] = [:]
    public private(set) var unfiledInputSessions: [Session.Ref] = []
    public private(set) var quickChatIDs: [String] = []
    public private(set) var managerIDs: [String] = []
    public private(set) var hasTopManager = false
    /// The goal manager's sidebar row (#280): it's working, and it answered since the user looked.
    public private(set) var managerRunning = false
    public private(set) var managerUnseen = false
    public private(set) var managerInboxCount = 0
    /// Quick chat's sidebar row (#303), marked as the goal manager's.
    public private(set) var quickChatRunning = false
    public private(set) var quickChatUnseen = false
    public private(set) var projects: [Project] = []
    /// Projects the user archived (#298): their headers in the project grouping say so.
    public private(set) var archivedProjectIDs: Set<String> = []
    public private(set) var agentsOff = false
    /// This host's Inbox items for the sidebar's count (`InboxQueue.count`).
    public private(set) var inbox = InboxTally()
    /// Its triggers waiting for the user's approval, for Scheduled goals' count.
    public private(set) var pendingTriggerCount = 0
    /// Run after every rebuild, once all its changes are made: this Mac adds up every host's
    /// counts (`inbox`, `pendingTriggerCount`) there, and the sidebar's outline updates its rows.
    @ObservationIgnored private var rebuildHandlers: [(id: Int, run: () -> Void)] = []
    @ObservationIgnored private var nextRebuildHandler = 0
    @discardableResult public func addRebuildHandler(_ run: @escaping () -> Void) -> Int {
        nextRebuildHandler += 1
        rebuildHandlers.append((nextRebuildHandler, run))
        return nextRebuildHandler
    }
    public func removeRebuildHandler(_ id: Int) { rebuildHandlers.removeAll { $0.id == id } }
    /// Number of rebuilds, for tests and the perf probe.
    @ObservationIgnored public private(set) var rebuilds = 0
    /// How long recent rebuilds took (seconds), for the view-cost probe.
    @ObservationIgnored public private(set) var rebuildDurations: [TimeInterval] = []
    @ObservationIgnored private weak var host: (any WorkspaceHost)?
    /// The time badge shades are measured from; tests set it.
    @ObservationIgnored public var now: () -> Date = { Date() }
    /// Told which goals just started needing you, in sidebar order, so the host can
    /// put them at the bottom of their section; returns whether the order changed.
    /// This Mac's sidebar keeps every host's order (#278), so a remote host's projection
    /// passes it on to this Mac's coordinator too.
    @ObservationIgnored private let enteredNeedsYou: (([String]) -> Bool)?
    /// Told when goals appear (and at the first build), so this Mac can save where they go.
    @ObservationIgnored private let goalsAdded: (() -> Void)?
    /// The IDs of this host's goals that are in a group on this Mac (#373). Nil: the
    /// host's own groups, as for this Mac's coordinator. A remote host's projection gets
    /// them from this Mac, which keeps every host's groups.
    @ObservationIgnored public var groupedIDs: (() -> Set<String>)? { didSet { markStale() } }
    @ObservationIgnored private var stale = false
    /// Changes wait to be applied; the host service waits for them like the sidebar does.
    var isStale: Bool { stale }
    @ObservationIgnored private var staleSince: Date?
    @ObservationIgnored private var recheckScheduled = false
    private func markStale() { stale = true; if staleSince == nil { staleSince = Date() } }
    /// Rebuilds before the next frame, for a change outside the host's own data (this Mac's
    /// groups of a remote host's goals, #373).
    public func setNeedsRebuild() { markStale() }
    #if canImport(Darwin)
    @ObservationIgnored private var observer: CFRunLoopObserver?
    #endif
    @ObservationIgnored private var subscription: AnyCancellable?
    @ObservationIgnored private var clock: Timer?

    public init(host: any WorkspaceHost, goalsAdded: (() -> Void)? = nil, enteredNeedsYou: (([String]) -> Bool)? = nil) {
        self.host = host
        self.enteredNeedsYou = enteredNeedsYou
        self.goalsAdded = goalsAdded
        rebuild()
        subscription = host.changes.sink { [weak self] _ in self?.markStale() }
        #if canImport(Darwin)
        // Runs before Core Animation commits (order 2,000,000), so a frame never
        // draws a projection older than the state that triggered it.
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.applyIfStale(deferringWhileTyping: true) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        #else
        // Linux has no render loop to apply changes before a frame (and no app that draws
        // this yet), so there a reader calls `applyIfStale()` before reading.
        #endif
        // Overdue checks depend on the clock, not only on changes.
        clock = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.markStale() } }
    }

    isolated deinit {
        #if canImport(Darwin)
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        #endif
        clock?.invalidate()
    }

    /// Brings the projection up to date now; used before reading it outside a render.
    /// The run-loop observer passes `deferringWhileTyping`, so the sidebar redraws
    /// in a pause in typing, like the rest of the window (see `ViewRefresh`).
    public func applyIfStale(deferringWhileTyping: Bool = false) {
        guard stale else { return }
        if deferringWhileTyping, let host, host.viewRefresh.typing {
            guard let since = staleSince, Date().timeIntervalSince(since) >= host.viewRefresh.maxDelay else {
                // Check again once typing pauses.
                if !recheckScheduled {
                    recheckScheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + ViewRefresh.pause) { [weak self] in self?.recheckScheduled = false; self?.applyIfStale(deferringWhileTyping: true) }
                }
                return
            }
        }
        staleSince = nil
        stale = false
        // Bodies that read the view hear first, so the rebuild handlers (the sidebar's
        // outline) see every change it tracked.
        host?.tracking.publish()
        rebuild()
    }

    private func rebuild() {
        guard let host else { return }
        // Its reads of the view are its own, not those of a body that asked it to apply.
        host.tracking.untracked { rebuildValues(host) }
        for handler in rebuildHandlers { handler.run() }
    }

    private func rebuildValues(_ host: any WorkspaceHost) {
        rebuilds += 1
        let began = ProcessInfo.processInfo.systemUptime
        defer { rebuildDurations.append(ProcessInfo.processInfo.systemUptime - began); if rebuildDurations.count > 2000 { rebuildDurations.removeFirst(1000) } }
        let grouped = groupedIDs?()
        var fresh = Self.compute(host.view, now: now(), grouped: grouped)
        // A goal that starts needing you goes to the bottom of Needs you, so going down
        // the section gives every goal a turn; a goal in a group keeps its place. You can
        // still drag it anywhere afterwards. The first build has nothing to compare.
        if let enteredNeedsYou, !goals.isEmpty {
            let entered = fresh.order.filter { id in
                guard fresh.goals[id]?.phase == .needsYou, let before = goals[id], before.phase != .needsYou else { return false }
                return !Self.grouped(id, in: fresh.goals)
            }
            if !entered.isEmpty, enteredNeedsYou(entered) { fresh = Self.compute(host.view, now: now(), grouped: grouped) }
        }
        let added = goalsAdded != nil && fresh.goals.keys.contains { goals[$0] == nil }
        if fresh.goals != goals {
            for (id, summary) in fresh.goals {
                if let cell = cells[id] { if cell.summary != summary { cell.summary = summary } } else { cells[id] = GoalCell(summary) }
            }
            for id in cells.keys where fresh.goals[id] == nil { cells[id] = nil }
            let placed = fresh.goals.mapValues(GoalPlacement.init)
            if placed != placements { placements = placed }
            goals = fresh.goals
        }
        if fresh.order != order { order = fresh.order }
        if fresh.savedOrder != savedOrder { savedOrder = fresh.savedOrder }
        if fresh.groups != groups { groups = fresh.groups }
        if fresh.children != children { children = fresh.children }
        if fresh.reviews != reviews { reviews = fresh.reviews }
        if fresh.unfiled != unfiledInputSessions { unfiledInputSessions = fresh.unfiled }
        if fresh.quickChatIDs != quickChatIDs { quickChatIDs = fresh.quickChatIDs }
        if fresh.managerIDs != managerIDs { managerIDs = fresh.managerIDs }
        if fresh.hasTopManager != hasTopManager { hasTopManager = fresh.hasTopManager }
        if fresh.managerRunning != managerRunning { managerRunning = fresh.managerRunning }
        if fresh.managerUnseen != managerUnseen { managerUnseen = fresh.managerUnseen }
        if fresh.managerInboxCount != managerInboxCount { managerInboxCount = fresh.managerInboxCount }
        if fresh.quickChatRunning != quickChatRunning { quickChatRunning = fresh.quickChatRunning }
        if fresh.quickChatUnseen != quickChatUnseen { quickChatUnseen = fresh.quickChatUnseen }
        if fresh.projects != projects { projects = fresh.projects }
        if fresh.archivedProjectIDs != archivedProjectIDs { archivedProjectIDs = fresh.archivedProjectIDs }
        if fresh.agentsOff != agentsOff { agentsOff = fresh.agentsOff }
        let tally = host.view.inboxTally()
        if tally != inbox { inbox = tally }
        if host.pendingTriggerCount != pendingTriggerCount { pendingTriggerCount = host.pendingTriggerCount }
        if added { goalsAdded?() }
    }

    /// Whether the goal or one of its parents is in a group.
    static func grouped(_ id: String, in goals: [String: GoalSummary]) -> Bool {
        var current = goals[id], seen = Set<String>()
        while let goal = current, seen.insert(goal.id).inserted {
            if goal.grouped { return true }
            current = goal.parentID.flatMap { goals[$0] }
        }
        return false
    }

    struct Values: Equatable {
        var goals: [String: GoalSummary]
        var order: [String]
        var savedOrder: [String]
        var groups: [GoalGroup] = []
        var children: [String: [String]]
        var reviews: [String: [SidebarReview]] = [:]
        var unfiled: [Session.Ref]
        var quickChatIDs: [String] = []
        var managerIDs: [String] = []
        var hasTopManager: Bool
        var managerRunning = false
        var managerUnseen = false
        var managerInboxCount = 0
        var quickChatRunning = false
        var quickChatUnseen = false
        var projects: [Project]
        var archivedProjectIDs: Set<String> = []
        var agentsOff: Bool
    }

    /// Everything the sidebar displays, from a workspace view. `reference` uses the
    /// view's own per-goal functions, which each walk the sessions; the default computes
    /// the same values with one pass over each goal family.
    static func compute(_ view: WorkspaceView, reference: Bool = false, now: Date = Date(), grouped: Set<String>? = nil) -> Values {
        let ordered = view.orderedGoals
        // This host's own groups hold its goals by ID (`SidebarOrder.key` with no host).
        let grouped = grouped ?? Set((view.state.goalGroups ?? []).flatMap(\.goals).filter { !SidebarOrder.isRemote($0) })
        let attentionIDs = Set(view.attention.map(\.sessionID)), heldUpIDs = Set(view.attention.filter(\.holdsAgent).map(\.sessionID))
        let sessionIDs = Set(view.state.sessions.map(\.id))
        var goals: [String: GoalSummary] = [:]
        var children: [String: [String]] = [:]
        var reviews: [String: [SidebarReview]] = [:]
        let recipients = view.messageRecipients
        for goal in ordered {
            let phase: GoalPhase, count: Int, running: Bool, busy: Bool, since: Date?
            let background = view.goalRunsInBackground(goal)
            if reference {
                phase = view.phase(of: goal); count = view.needsYouCount(goal); running = view.goalHasRunningWork(goal); busy = background && view.goalIsBusy(goal)
                since = phase == .needsYou ? view.oldestRequestDate(goal) : nil
            } else {
                let family = view.goalFamily(goal)
                let sessions = family.flatMap { view.goalAssociatedSessions($0) }
                let actions = family.filter { $0.status != "done" }.reduce(0) { $0 + $1.humanActions.count }
                var seen = Set<String>()
                if !attentionIDs.isEmpty {
                    for source in family where source.status != "done" {
                        for session in view.goalAssociatedSessions(source) where !session.archived && attentionIDs.contains(session.id) && sessionIDs.contains(session.id) { seen.insert(session.id) }
                    }
                }
                // A remote lead's request for a local task waits for the user (pending) or for the Mac (claimed) (#313).
                let open = family.filter { $0.status != "done" && $0.localTasks != nil }.flatMap { $0.localTasks! }
                count = actions + seen.count + open.filter { $0.state == .pending }.count
                running = goal.status != "done" && sessions.contains { !$0.archived && ($0.activeTurn != nil || view.waitingSessionIDs.contains($0.id) || view.hasBackgroundWork($0)) }
                let working = sessions.contains { !$0.archived && $0.activity == "Running" && $0.activeTurn != nil && !heldUpIDs.contains($0.id) }
                busy = background && goal.status != "done" && (running || view.goalHasUndeliveredWork(family: family, sessions: sessions, recipients: recipients))
                let state = view.goalWorkState(goal)
                if goal.status == "done" { phase = .done }
                else if view.goalViewStatus(goal) == "snoozed" { phase = .snoozed }
                else if count > 0 || state == .human { phase = .needsYou }
                else if state == .external { phase = .waiting }
                else if !goal.checks.isEmpty && !working { phase = .waiting }
                else if running { phase = .working }
                else if open.contains(where: { $0.state == .claimed }) { phase = .waiting }
                else { phase = .idle }
                since = phase == .needsYou ? view.oldestRequestDate(family: family, inputSessionIDs: seen) : nil
            }
            goals[goal.id] = GoalSummary(
                id: goal.id, title: goal.title, detail: goal.detail, parentID: goal.parentGoalID, status: goal.status,
                viewStatus: view.goalViewStatus(goal), phase: phase, needsYouCount: count, needsYouShade: Coordinator.needsYouShade(waitingSince: since, now: now), waitingSince: since,
                running: running, attentionNote: view.attentionNote(goal), icon: view.goalIcon(goal),
                projectIDs: view.goalProjectIDs(goal), nextCheck: goal.checks.first?.nextCheck, finishedAt: goal.completedAt ?? goal.updatedAt,
                hasLead: goal.coordinatorGeneration != nil, automaticOwner: goal.automaticOwner == true, reviewSending: goal.reviewState == "sending",
                hasCatalogProject: view.goalProjectIDs(goal).first.map { id in view.projects.contains { $0.id == id } } ?? false,
                unseenUpdate: goal.unseenUpdateAt != nil, grouped: grouped.contains(goal.id),
                background: background, busy: busy,
                backgroundProblem: goal.backgroundProblems.flatMap { $0.isEmpty ? nil : $0.map(\.reason).joined(separator: "\n") },
                closedInBackground: goal.status == "done" && goal.closedInBackground == true, move: goal.move)
            let kids = view.goalChildren(goal.id).map(\.id)
            if !kids.isEmpty { children[goal.id] = kids }
            if goal.reviewGuides != nil { let listed = SidebarReview.list(goal); if !listed.isEmpty { reviews[goal.id] = listed } }
        }
        return Values(goals: goals, order: ordered.map(\.id), savedOrder: view.state.goalOrder ?? [], groups: view.state.goalGroups ?? [], children: children, reviews: reviews,
                      unfiled: view.unfiledInputSessions.map { Session.Ref(id: $0.id, title: $0.title) },
                      quickChatIDs: view.quickChats.map(\.id), managerIDs: view.goalManagers.map(\.id), hasTopManager: view.topManager != nil,
                      managerRunning: view.topManager.map { $0.activeTurn != nil || view.hasBackgroundWork($0) } ?? false,
                      managerUnseen: view.managerDiscussionUnseen,
                      managerInboxCount: view.managerInboxCount,
                      quickChatRunning: view.quickChat.map { $0.activeTurn != nil || view.hasBackgroundWork($0) } ?? false,
                      quickChatUnseen: view.quickChatDiscussionUnseen, projects: view.projects,
                      archivedProjectIDs: Set((view.state.archivedProjects ?? [:]).keys),
                      agentsOff: view.state.settings.executable.contains("/agents-off/"))
    }

    /// Whether the projection equals what the coordinator's own functions give
    /// now; the consistency check used by tests and the perf probe.
    public var matchesModel: Bool {
        guard let host else { return false }
        // Row cells and placements must agree with the summaries they're split from.
        guard cells.count == goals.count, goals.allSatisfy({ cells[$0.key]?.summary == $0.value }),
              placements == goals.mapValues(GoalPlacement.init) else { return false }
        return Values(goals: goals, order: order, savedOrder: savedOrder, groups: groups, children: children, reviews: reviews, unfiled: unfiledInputSessions, quickChatIDs: quickChatIDs, managerIDs: managerIDs, hasTopManager: hasTopManager, managerRunning: managerRunning, managerUnseen: managerUnseen, managerInboxCount: managerInboxCount, quickChatRunning: quickChatRunning, quickChatUnseen: quickChatUnseen, projects: projects, archivedProjectIDs: archivedProjectIDs, agentsOff: agentsOff) == Self.compute(host.view, reference: true, now: now(), grouped: groupedIDs?())
    }
}

extension Session {
    /// A session as a list shows it.
    public struct Ref: Equatable, Identifiable {
        public let id: String
        public let title: String
    }
}
