import Foundation

/// One thing that's waiting on the user: an open human action on a goal, or a
/// live agent question/approval.
public struct NeedsYouItem: Equatable {
    public enum Kind: Equatable {
        case action(goalID: String, action: String)
        case attention(sessionID: String, attentionID: String)
        /// A remote lead's request for a local task, waiting for approval on the Mac (#313).
        case localTask(goalID: String, taskID: String)
    }
    public let kind: Kind
    public let date: Date
    /// The remote host it's on (`RemoteHostConfig.id`); nil for this Mac's (step 6c).
    public let hostID: String?
    public init(kind: Kind, date: Date, hostID: String? = nil) { self.kind = kind; self.date = date; self.hostID = hostID }
    /// A stable identity for ordering ties and the cycle cursor.
    public var key: String {
        let host = hostID.map { "host:" + $0 + ":" } ?? ""
        switch kind {
        case .action(let goal, let action): return host + "action:" + goal + ":" + action
        case .attention(let session, let id): return host + "attention:" + session + ":" + id
        case .localTask(let goal, let task): return host + "localTask:" + goal + ":" + task
        }
    }
}

/// One ⌘J stop: a sidebar row that needs you, opened at its oldest request.
public struct NeedsYouStop: Equatable {
    /// The goal's ID, or for an agent's question outside any goal, its item's key.
    public let key: String
    public let item: NeedsYouItem
    public init(key: String, item: NeedsYouItem) { self.key = key; self.item = item }
}

/// ⌘J / ⇧⌘J go down (up) the sidebar's rows that need you, one goal at a time,
/// wrapping around, so the selection shows where you are in the list.
public enum NeedsYouCycle {
    /// Oldest first, for picking each goal's first request.
    public static func ordered(_ items: [NeedsYouItem]) -> [NeedsYouItem] {
        items.sorted { $0.date == $1.date ? $0.key < $1.key : $0.date < $1.date }
    }
    /// One stop per goal in `rows` order (the sidebar's), each at the goal's oldest
    /// request. Agents' questions outside any goal (`goalOf` is nil) come first, as
    /// the sidebar shows them above the goals; goals missing from `rows` come last,
    /// oldest first.
    public static func stops(_ items: [NeedsYouItem], rows: [String], goalOf: (NeedsYouItem) -> String?) -> [NeedsYouStop] {
        let rank = Dictionary(rows.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        var loose: [NeedsYouStop] = [], first: [String: NeedsYouItem] = [:], arrival: [String] = []
        for item in ordered(items) {
            guard let goal = goalOf(item) else { loose.append(NeedsYouStop(key: item.key, item: item)); continue }
            if first[goal] == nil { first[goal] = item; arrival.append(goal) }
        }
        let listed = arrival.filter { rank[$0] != nil }.sorted { rank[$0]! < rank[$1]! }
        let unlisted = arrival.filter { rank[$0] == nil }
        return loose + (listed + unlisted).map { NeedsYouStop(key: $0, item: first[$0]!) }
    }
    /// The index of the stop after (or before) `anchor`, wrapping around; nil when
    /// there are none. An anchor that has left the list (you answered it) is found
    /// in `previous`, the list when you got there, and ⌘J moves on from its place.
    public static func step(_ keys: [String], anchor: String?, previous: [String] = [], forward: Bool = true) -> Int? {
        guard !keys.isEmpty else { return nil }
        guard let anchor else { return forward ? 0 : keys.count - 1 }
        if let index = keys.firstIndex(of: anchor) {
            return forward ? (index + 1) % keys.count : (index + keys.count - 1) % keys.count
        }
        guard let place = previous.firstIndex(of: anchor) else { return forward ? 0 : keys.count - 1 }
        let present = Set(keys)
        let next = forward ? previous[(place + 1)...].first(where: present.contains) : previous[..<place].last(where: present.contains)
        return next.flatMap(keys.firstIndex(of:)) ?? (forward ? 0 : keys.count - 1)
    }
}

/// Back/forward gestures besides the Go menu's ⌘[ / ⌘] (#190): ⌘← / ⌘→, which
/// most apps use and mouse side buttons are often mapped to, the mouse's own
/// back and forward buttons (buttons 4 and 5, which AppKit numbers 3 and 4), and
/// the navigation swipe that mouse drivers such as Logi Options+ send for those
/// buttons and a three-finger trackpad swipe can send (#231).
public enum BackForwardGesture {
    /// ⌘← (false, back) or ⌘→ (true, forward) with no other modifier; nil for any other key.
    public static func key(code: UInt16, command: Bool, otherModifiers: Bool) -> Bool? {
        guard command, !otherModifiers else { return nil }
        switch code {
        case 123: return false
        case 124: return true
        default: return nil
        }
    }
    /// The back (false) or forward (true) mouse button; nil for any other button.
    public static func mouseButton(_ number: Int) -> Bool? {
        switch number {
        case 3: return false
        case 4: return true
        default: return nil
        }
    }
    /// The direction of a navigation swipe (`NSEvent.EventType.swipe`): a positive
    /// `deltaX` goes back (false), a negative one forward (true). Each press of a
    /// Logi side button sends a began event with `deltaX` 0 and then one with the
    /// direction; the first is nil, so a press moves one step.
    public static func swipe(deltaX: Double) -> Bool? {
        if deltaX > 0 { return false }
        if deltaX < 0 { return true }
        return nil
    }
}

/// Back/forward through visited places (⌘[ / ⌘], ⌘← / ⌘→). Revisiting the current
/// destination is ignored; visiting after going back drops the forward list.
public struct NavigationHistory<Element: Equatable>: Equatable {
    public private(set) var back: [Element] = []
    public private(set) var forward: [Element] = []
    public private(set) var current: Element?
    public let limit: Int
    public init(limit: Int = 100) { self.limit = max(1, limit) }
    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    public mutating func visit(_ element: Element) {
        guard element != current else { return }
        if let current { back.append(current) }
        if back.count > limit { back.removeFirst(back.count - limit) }
        current = element; forward.removeAll()
    }
    /// Moves back to the newest entry that's still valid, discarding invalid ones
    /// (for example a deleted goal).
    public mutating func goBack(where valid: (Element) -> Bool = { _ in true }) -> Element? {
        while let candidate = back.popLast() {
            guard valid(candidate), candidate != current else { continue }
            if let current { forward.append(current) }
            current = candidate; return candidate
        }
        return nil
    }
    public mutating func goForward(where valid: (Element) -> Bool = { _ in true }) -> Element? {
        while let candidate = forward.popLast() {
            guard valid(candidate), candidate != current else { continue }
            if let current { back.append(current) }
            current = candidate; return candidate
        }
        return nil
    }
}

/// Each window has its own page history. Inbox visits also carry a card, so an Inbox
/// walk has a separate history with a guaranteed way back to its opening page.
public struct WorkspaceHistory<Place: Equatable> {
    public enum Move: Equatable {
        case page(Place)
        case leaveInbox(Place?)
    }

    private var workspace = NavigationHistory<Place>()
    private var inbox: NavigationHistory<Place>?
    public var isInInbox: Bool { inbox != nil }
    public var canGoBack: Bool { canGo(forward: false) }
    public var canGoForward: Bool { canGo(forward: true) }

    public init() {}

    public func canGo(forward: Bool, where valid: (Place) -> Bool = { _ in true }) -> Bool {
        if !forward && isInInbox { return true }
        let openHistory = inbox ?? workspace
        return (forward ? openHistory.forward : openHistory.back).contains { $0 != openHistory.current && valid($0) }
    }

    public mutating func visit(_ place: Place) {
        if inbox != nil { inbox?.visit(place) }
        else { workspace.visit(place) }
    }

    public mutating func enterInbox(from place: Place) {
        guard inbox == nil else { return }
        workspace.visit(place)
        inbox = NavigationHistory()
    }

    /// An explicit exit stays on the page and leaves the visited pages in ordinary history.
    public mutating func exitInbox(at place: Place, normalizing: (Place) -> Place = { $0 }) {
        guard let inbox else { return }
        self.inbox = nil
        for entry in inbox.back { workspace.visit(normalizing(entry)) }
        workspace.visit(place)
    }

    public mutating func go(forward: Bool, where valid: (Place) -> Bool = { _ in true }) -> Move? {
        if inbox != nil {
            let page = forward ? inbox?.goForward(where: valid) : inbox?.goBack(where: valid)
            if let page { return .page(page) }
            guard !forward else { return nil }
            inbox = nil
            if let origin = workspace.current, valid(origin) { return .leaveInbox(origin) }
            return .leaveInbox(workspace.goBack(where: valid))
        }
        let page = forward ? workspace.goForward(where: valid) : workspace.goBack(where: valid)
        return page.map(Move.page)
    }
}

/// Most recently visited first, without duplicates.
public struct RecentList: Equatable {
    public private(set) var items: [String] = []
    public let limit: Int
    public init(limit: Int = 30) { self.limit = max(1, limit) }
    public mutating func visit(_ id: String) {
        items.removeAll { $0 == id }; items.insert(id, at: 0)
        if items.count > limit { items.removeLast(items.count - limit) }
    }
    public mutating func remove(_ id: String) { items.removeAll { $0 == id } }
}

public enum NavigationRecents {
    /// Recently visited targets first (most recent first, skipping the current
    /// destination so ↩ on an empty query goes back to the previous one), then
    /// every other target in its original order.
    public static func order(_ targets: [NavigationTarget], recent: [String], current: String? = nil) -> [NavigationTarget] {
        let byID = Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var result: [NavigationTarget] = []
        for id in recent where id != current {
            guard let target = byID[id], seen.insert(id).inserted else { continue }
            result.append(target)
        }
        return result + targets.filter { !seen.contains($0.id) }
    }
}

@MainActor extension Coordinator {
    public func needsYouItems() -> [NeedsYouItem] { view.needsYouItems() }
}

/// ⌘R in a goal (#228): the reply box opens answering the goal's first open
/// request, and ⌘R in the reply box moves to the next request, then to no
/// request (an ordinary reply), then around again. Only the goal's own
/// requests take part: a subgoal's request is answered in the subgoal.
public enum ReplyTargetCycle {
    /// The target when the reply box opens: the current one while it's still
    /// open, otherwise the first request (nil when there are none).
    public static func opening(current: String?, requests: [String]) -> String? {
        if let current, requests.contains(current) { return current }
        return requests.first
    }
    /// The target after `current`; nil (no request) follows the last one.
    public static func next(after current: String?, requests: [String]) -> String? {
        guard let current, let index = requests.firstIndex(of: current) else { return requests.first }
        return index + 1 < requests.count ? requests[index + 1] : nil
    }
}

/// Goal → Reply to a Request… (#140): the requests the reply can address,
/// numbered for the keyboard, plus a way back to an ordinary reply when one is chosen.
public struct ReplyTargetChoice: Equatable {
    /// The request, or nil for "no request".
    public let action: String?
    /// The subgoal it comes from, when it isn't this goal's own.
    public let subgoalID: String?, subgoalTitle: String?
    /// "1"–"9" for the first nine requests, "0" for no request, "" after that.
    public let key: String
    public let current: Bool

    /// `requests` are (goal ID, goal title, action) in Needs-you order.
    public static func choices(goalID: String, requests: [(goalID: String, goalTitle: String, action: String)], current: String?) -> [ReplyTargetChoice] {
        var list = requests.enumerated().map { n, request in
            let own = request.goalID == goalID
            return ReplyTargetChoice(action: request.action, subgoalID: own ? nil : request.goalID, subgoalTitle: own ? nil : request.goalTitle,
                                     key: n < 9 ? String(n + 1) : "", current: own && request.action == current)
        }
        if let current, requests.contains(where: { $0.goalID == goalID && $0.action == current }) {
            list.append(ReplyTargetChoice(action: nil, subgoalID: nil, subgoalTitle: nil, key: "0", current: false))
        }
        return list
    }
}

extension WorkspaceView {
    /// Everything waiting on the user, for ⌘J. Goals that are done or snoozed
    /// (including those paused by a snoozed ancestor) are skipped. Each action
    /// belongs to the goal that raised it, so a subgoal's request opens the
    /// subgoal, as its Reply button does in the parent's Needs-you panel. An
    /// action is dated by the discussion entry that last posted it.
    public func needsYouItems() -> [NeedsYouItem] {
        if let cached = storage.needsYouItems { tracking?.replay(cached.reads, from: self); return cached.items }
        guard let tracking else { return computeNeedsYouItems() }
        let (items, reads) = tracking.recording { computeNeedsYouItems() }
        storage.needsYouItems = (items, reads)
        return items
    }
    private func computeNeedsYouItems() -> [NeedsYouItem] {
        var items: [NeedsYouItem] = []
        for goal in state.goals ?? [] where goal.status != "done" && goalViewStatus(goal) == "active" {
            let entries = goal.ledgerEntries ?? []
            for action in goal.humanActions {
                let date = entries.last { $0.actions.contains(action) }?.createdAt ?? goal.updatedAt
                items.append(NeedsYouItem(kind: .action(goalID: goal.id, action: action), date: date))
            }
            for task in goal.localTasks ?? [] where task.state == .pending {
                items.append(NeedsYouItem(kind: .localTask(goalID: goal.id, taskID: task.id), date: task.createdAt))
            }
        }
        let live = Set(state.sessions.filter { !$0.archived }.map(\.id))
        for request in attention where live.contains(request.sessionID) {
            items.append(NeedsYouItem(kind: .attention(sessionID: request.sessionID, attentionID: request.id), date: request.receivedAt))
        }
        return NeedsYouCycle.ordered(items)
    }

    /// Whether `needsYouItems()` lists anything, found without dating or ordering the list.
    /// The Go menu asks this on every keystroke, as AppKit validates menus to match key
    /// equivalents (#432).
    public func hasNeedsYouItems() -> Bool {
        if let cached = storage.needsYouItems { tracking?.replay(cached.reads, from: self); return !cached.items.isEmpty }
        let goals = state.goals ?? []
        for i in goals.indices where goals[i].status != "done" && (!goals[i].humanActions.isEmpty || goals[i].localTasks?.contains(where: { $0.state == .pending }) == true) {
            if goalViewStatus(goals[i]) == "active" { return true }
        }
        guard !attention.isEmpty else { return false }
        let live = Set(state.sessions.lazy.filter { !$0.archived }.map(\.id))
        return attention.contains { live.contains($0.sessionID) }
    }
}
