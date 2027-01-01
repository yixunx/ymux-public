import Foundation
#if canImport(Combine)
import Combine
#endif
import Observation

/// What the window's SwiftUI bodies read of a host's `view`, so that each body redraws when
/// what it read changes, and only then (docs/architecture.md, "View updates").
///
/// Reading a field of `WorkspaceView` tells its host's tracking, and Swift Observation
/// records that for the body being drawn. After the host changes, `publish()` runs once
/// before the next frame: it compares the new view with the one it last published and bumps
/// the cells of what changed, which redraws the bodies that read them.
///
/// A field counts whole: a body that reads `state.sessions` redraws when any session
/// changes. A query that needs less goes through `derived(_:_:_:_:)`, which reads the view
/// untracked and tracks its own result instead, so a body showing one goal's agents redraws
/// when those change. A query's result is worked out again only when a field it read
/// changed. Reads of the host itself rather than its view (drafts, review capabilities,
/// trigger listings) track `.host`, which every change bumps.
///
/// A value the view caches (`needsYouItems`) tracks what computing it read each time it's
/// returned (`recording` and `replay`), or a body that got the cached value wouldn't hear
/// when its inputs change.
///
/// Every read is tracked, at least as a whole field, so a missed refinement costs a redraw,
/// never a stale view. Main thread only, like the hosts.
public final class ViewTracking {
    /// A field of `WorkspaceView`: its state's fields, its live status, and `.host` for reads of the host itself.
    public enum Field: Int, CaseIterable {
        case settings, sessions, goals, goalOrder, goalGroups, goalPinnedSessionIDs, scheduledGoals, managerDiscussion, quickChatDiscussion
        case projectIcons, archivedProjects, supervisorUpdates, workspaceBindings
        case projects, attention, waitingSessionIDs, claudeBackgroundTasks, claudeStartingTurns, claudeStartProblems, restartingAgents, claudeReady
        case claudeNotConnected, reconnectAttempts, restoringSessionIDs, wakingSessionIDs, lostConversationIDs, embeddedAttachments
        case connection, connectionDetail, sessionRestoration, hostDraining, drainingSince, drainTurns, restoreFailures, busy, updateRetry
        case sendingReviewsTo, discoveringProjects, projectDiscoveryError, ledgerExportErrors, pullRequestPollsRunning, hostInfo, modelChoices, hostError
        /// The host's own state outside its view; any change bumps it.
        case host

        var bit: UInt64 { 1 << UInt64(rawValue) }
        /// A field of `WorkspaceView.State`, rather than of the view's live status.
        var isStored: Bool { rawValue <= Field.workspaceBindings.rawValue }
    }

    /// Fields read, as a set.
    public struct Reads {
        var mask: UInt64 = 0
    }

    @Observable final class Cell {
        var version = 0
    }

    /// A query's result, kept to compare with the next view's.
    final class Derived {
        let cell = Cell()
        var value: Any
        /// The fields computing `value` read: the result can only change when one of them does.
        var deps: UInt64
        /// `value` came from a view newer than the published one: the next publish checks it whatever changed.
        var unverified: Bool
        /// A body read a different value than `value`: the next publish bumps it.
        var stale = false
        /// Read since the last sweep.
        var read = true
        /// Bumped, and not read since: every body that read it was told, and none read it again.
        var orphan = false
        let compute: (WorkspaceView) -> Any
        let same: (Any, Any) -> Bool
        init(value: Any, deps: UInt64, unverified: Bool, compute: @escaping (WorkspaceView) -> Any, same: @escaping (Any, Any) -> Bool) {
            self.value = value; self.deps = deps; self.unverified = unverified; self.compute = compute; self.same = same
        }
    }
    struct DerivedKey: Hashable {
        let name: String
        let id: String
    }

    private var fieldCells: [Cell?] = Array(repeating: nil, count: Field.allCases.count)
    private var derivedCells: [DerivedKey: Derived] = [:]
    private var suppressed = 0
    private var recorders: [Reads] = []
    private var published: WorkspaceView?
    private var publishedState: ObjectIdentifier?
    private var publishedStorage: ObjectIdentifier?
    /// Fields bodies read from a view newer than the published one, by the object read.
    private var ahead: [ObjectIdentifier: (object: AnyObject, mask: UInt64)] = [:]
    private var dirty = false
    private var hostChanged = false
    private var lastSweep = ProcessInfo.processInfo.systemUptime
    private let current: () -> WorkspaceView?
    private var subscription: AnyCancellable?
    #if canImport(Darwin)
    private var observer: CFRunLoopObserver?
    #endif
    /// Publishes so far, and how many bumped something; for the probes.
    public private(set) var publishes = 0, bumps = 0
    /// Queries tracked now; for the probes and tests.
    public var derivedCount: Int { derivedCells.count }
    /// Each publish's bumped fields and queries, for the probes; nil unless set.
    public var onPublish: (([String]) -> Void)?
    /// Above this many queries, a sweep asks the readers of those not read lately whether they still do.
    static var sweepAbove = 400
    /// How long a sweep waits after the last one.
    static var sweepEvery: TimeInterval = 10

    /// Follows a host's change notifications; `current` gives the host's view now.
    public init(changes: ObservableObjectPublisher, current: @escaping () -> WorkspaceView?) {
        self.current = current
        subscription = changes.sink { [weak self] _ in self?.dirty = true; self?.hostChanged = true }
        #if canImport(Darwin)
        // Runs before Core Animation commits (order 2,000,000), like `WorkspaceProjection`,
        // so a frame never draws a body older than the state that changed.
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.publish() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        #endif
    }

    deinit {
        #if canImport(Darwin)
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        #endif
    }

    /// Something read `field` of `object` (the view's state or its storage; nil for `.host`).
    @inline(__always) func access(_ field: Field, _ object: AnyObject? = nil) {
        if !recorders.isEmpty { recorders[recorders.count - 1].mask |= field.bit }
        guard suppressed == 0 else { return }
        if published == nil { baseline() }
        if let object {
            let id = ObjectIdentifier(object)
            if id != publishedState && id != publishedStorage { readAhead(field, object, id) }
        }
        let cell: Cell
        if let existing = fieldCells[field.rawValue] { cell = existing } else { cell = Cell(); fieldCells[field.rawValue] = cell }
        _ = cell.version
    }

    /// A body read a view newer than the published one: the field may change back before the
    /// next publish, which would then see no change, so the publish compares it with what was read.
    private func readAhead(_ field: Field, _ object: AnyObject, _ id: ObjectIdentifier) {
        if ahead[id] != nil { ahead[id]!.mask |= field.bit; return }
        // A view a body kept from before isn't the host's now; what it shows is its parent's to redraw.
        guard let now = current(), object === now.storage || object === now.storage.state else { return }
        ahead[id] = (object, field.bit)
        dirty = true
    }

    /// `compute`'s result for `view`, tracked as itself: a body that reads it redraws when it
    /// changes, not when everything `compute` reads does. `name` and `id` say what it is;
    /// the same pair must always mean the same computation, and `compute` reads only the view
    /// it's given.
    func derived<T: Equatable>(_ view: WorkspaceView, _ name: String, _ id: String, _ compute: @escaping (WorkspaceView) -> T) -> T {
        let key = DerivedKey(name: name, id: id)
        // A read of the published view gets the value the last publish worked out (or one worked
        // out from that view since) without working it out again. Not while a publish works
        // values out: one it hasn't reached yet would still be the previous view's.
        if suppressed == 0, let entry = derivedCells[key], !entry.unverified, ObjectIdentifier(view.storage) == publishedStorage,
           let value = entry.value as? T {
            if !recorders.isEmpty { recorders[recorders.count - 1].mask |= entry.deps }
            entry.read = true
            entry.orphan = false
            _ = entry.cell.version
            return value
        }
        recorders.append(Reads())
        suppressed += 1
        let value = compute(view)
        suppressed -= 1
        let deps = recorders.removeLast().mask
        // A cached value being worked out tracks the fields the query read.
        if !recorders.isEmpty { recorders[recorders.count - 1].mask |= deps }
        guard suppressed == 0 else { return value }
        if published == nil { baseline() }
        let entry: Derived
        if let existing = derivedCells[key] {
            entry = existing
            if !entry.stale, entry.value as? T != value, let now = current(), view.storage === now.storage {
                entry.stale = true
                dirty = true
            }
        } else {
            let unverified = ObjectIdentifier(view.storage) != publishedStorage
            entry = Derived(value: value, deps: deps, unverified: unverified, compute: { compute($0) }, same: { $0 as? T == $1 as? T })
            derivedCells[key] = entry
            if unverified { dirty = true }
        }
        entry.read = true
        entry.orphan = false
        _ = entry.cell.version
        return value
    }

    /// The first read sets what the next publish compares with: the view then.
    private func baseline() {
        suppressed += 1
        setPublished(current())
        suppressed -= 1
    }

    private func setPublished(_ view: WorkspaceView?) {
        published = view
        publishedState = view.map { ObjectIdentifier($0.storage.state) }
        publishedStorage = view.map { ObjectIdentifier($0.storage) }
    }

    /// `compute`'s result and the fields it read, for a cache to `replay` when it returns the result again.
    func recording<T>(_ compute: () -> T) -> (T, Reads) {
        recorders.append(Reads())
        let value = compute()
        let reads = recorders.removeLast()
        if !recorders.isEmpty { recorders[recorders.count - 1].mask |= reads.mask }
        return (value, reads)
    }

    /// Tracks what a cached value's computation read from `view`, as if it had run again.
    func replay(_ reads: Reads, from view: WorkspaceView) {
        guard reads.mask != 0 else { return }
        for field in Field.allCases where reads.mask & field.bit != 0 {
            let object: AnyObject? = field == .host ? nil : field.isStored ? view.storage.state as AnyObject : view.storage
            access(field, object)
        }
    }

    /// Reads the view without tracking (a query's own computation, a comparison).
    public func untracked<T>(_ read: () -> T) -> T {
        suppressed += 1
        defer { suppressed -= 1 }
        return read()
    }

    /// Bumps the cells of whatever changed since the last publish. The run-loop observer
    /// calls it before each frame; elsewhere (Linux, tests) call it after a change.
    public func publish() {
        guard dirty else { return }
        dirty = false
        guard let new = current() else { return }
        let old = published
        setPublished(new)
        publishes += 1
        suppressed += 1
        defer { suppressed -= 1 }
        var changed: UInt64 = 0
        for field in Field.allCases {
            if field == .host { if hostChanged { changed |= field.bit } }
            else if let old { if Self.differs(field, old.storage, new.storage) { changed |= field.bit } }
            else { changed |= field.bit }
        }
        hostChanged = false
        // What bodies read ahead of the published view, should it have changed again since.
        var bump = changed
        for (_, read) in ahead {
            for field in Field.allCases where read.mask & field.bit != 0 && bump & field.bit == 0 {
                if Self.differs(field, from: read.object, new.storage) { bump |= field.bit }
            }
        }
        ahead.removeAll(keepingCapacity: true)
        var bumped: [String] = []
        var any = false
        for field in Field.allCases where bump & field.bit != 0 {
            guard let cell = fieldCells[field.rawValue] else { continue }
            cell.version &+= 1
            any = true
            if onPublish != nil { bumped.append("\(field)") }
        }
        for (key, entry) in derivedCells {
            // Every body that read it heard it change, and none read it again.
            if entry.orphan { derivedCells[key] = nil; continue }
            var changes = entry.stale
            entry.stale = false
            if entry.unverified || entry.deps & changed != 0 {
                recorders.append(Reads())
                let value = entry.compute(new)
                entry.deps = recorders.removeLast().mask
                entry.unverified = false
                if !entry.same(entry.value, value) { entry.value = value; changes = true }
            }
            guard changes else { continue }
            entry.cell.version &+= 1
            entry.orphan = true
            any = true
            if onPublish != nil { bumped.append(key.name + ":" + key.id) }
        }
        sweep()
        if any { bumps += 1 }
        onPublish?(bumped)
    }

    /// When there are many queries, those no body read lately are bumped: a body that still
    /// shows one reads it again and keeps it, and the next publish drops the rest. Host work
    /// that asks a query outside any body leaves one behind, as does a page that closed.
    private func sweep() {
        guard derivedCells.count > Self.sweepAbove else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSweep > Self.sweepEvery else { return }
        lastSweep = now
        for entry in derivedCells.values {
            if !entry.read && !entry.orphan { entry.cell.version &+= 1; entry.orphan = true; dirty = true }
            entry.read = false
        }
    }

    /// Whether `field` shows something else in `new` than in the state or storage `object`.
    static func differs(_ field: Field, from object: AnyObject, _ new: WorkspaceView.Storage) -> Bool {
        if let storage = object as? WorkspaceView.Storage { return differs(field, storage, new) }
        if let state = object as? WorkspaceView.State { return field.isStored ? differs(field, state, new.state) : true }
        return true
    }

    /// Whether `field` shows something else in `b` than in `a`.
    static func differs(_ field: Field, _ a: WorkspaceView.Storage, _ b: WorkspaceView.Storage) -> Bool {
        if field.isStored { return differs(field, a.state, b.state) }
        switch field {
        case .projects: return a.projects != b.projects
        case .attention: return !Attention.same(a.attention, b.attention)
        case .waitingSessionIDs: return a.waitingSessionIDs != b.waitingSessionIDs
        case .claudeBackgroundTasks: return a.claudeBackgroundTasks != b.claudeBackgroundTasks
        case .claudeStartingTurns: return a.claudeStartingTurns != b.claudeStartingTurns
        case .claudeStartProblems: return a.claudeStartProblems != b.claudeStartProblems
        case .restartingAgents: return a.restartingAgents != b.restartingAgents
        case .claudeReady: return a.claudeReady != b.claudeReady
        case .claudeNotConnected: return a.claudeNotConnected != b.claudeNotConnected
        case .reconnectAttempts: return a.reconnectAttempts != b.reconnectAttempts
        case .restoringSessionIDs: return a.restoringSessionIDs != b.restoringSessionIDs
        case .wakingSessionIDs: return a.wakingSessionIDs != b.wakingSessionIDs
        case .lostConversationIDs: return a.lostConversationIDs != b.lostConversationIDs
        case .embeddedAttachments: return a.embeddedAttachments != b.embeddedAttachments
        case .connection: return a.connection != b.connection
        case .connectionDetail: return a.connectionDetail != b.connectionDetail
        case .sessionRestoration: return a.sessionRestoration != b.sessionRestoration
        case .hostDraining: return a.hostDraining != b.hostDraining
        case .drainingSince: return a.drainingSince != b.drainingSince
        case .drainTurns: return a.drainTurns != b.drainTurns
        case .restoreFailures: return a.restoreFailures != b.restoreFailures
        case .busy: return a.busy != b.busy
        case .updateRetry:
            return a.updateRetry.count != b.updateRetry.count || a.updateRetry.contains { key, value in
                guard let other = b.updateRetry[key] else { return true }
                return value.attempts != other.attempts || value.next != other.next || value.reason != other.reason
            }
        case .sendingReviewsTo: return a.sendingReviewsTo != b.sendingReviewsTo
        case .discoveringProjects: return a.discoveringProjects != b.discoveringProjects
        case .projectDiscoveryError: return a.projectDiscoveryError != b.projectDiscoveryError
        case .ledgerExportErrors: return a.ledgerExportErrors != b.ledgerExportErrors
        case .pullRequestPollsRunning: return a.pullRequestPollsRunning != b.pullRequestPollsRunning
        case .hostInfo: return a.host != b.host || a.remote != b.remote
        case .modelChoices: return a.modelChoices != b.modelChoices
        case .hostError: return a.hostError != b.hostError
        default: return true
        }
    }

    /// Whether the stored `field` holds something else in `t` than in `s`.
    static func differs(_ field: Field, _ s: WorkspaceView.State, _ t: WorkspaceView.State) -> Bool {
        if s === t { return false }
        switch field {
        case .settings: return s._settings != t._settings
        case .sessions: return s._sessions != t._sessions
        case .goals: return s._goals != t._goals
        case .goalOrder: return s._goalOrder != t._goalOrder
        case .goalGroups: return s._goalGroups != t._goalGroups
        case .goalPinnedSessionIDs: return s._goalPinnedSessionIDs != t._goalPinnedSessionIDs
        case .scheduledGoals: return s._scheduledGoals != t._scheduledGoals
        case .managerDiscussion: return s._managerDiscussion != t._managerDiscussion || s._additionalManagerDiscussions != t._additionalManagerDiscussions
        case .quickChatDiscussion: return s._quickChatDiscussion != t._quickChatDiscussion || s._additionalQuickChatDiscussions != t._additionalQuickChatDiscussions
        case .projectIcons: return s._projectIcons != t._projectIcons
        case .archivedProjects: return s._archivedProjects != t._archivedProjects
        case .supervisorUpdates: return s._supervisorUpdates != t._supervisorUpdates
        case .workspaceBindings: return s._workspaceBindings != t._workspaceBindings
        default: return true
        }
    }
}

extension Attention {
    /// Whether two lists hold the same requests. A request's content doesn't change
    /// once it arrives; a new one has a new ID or generation. Only questions that Codex
    /// doesn't wait for can be answered one by one.
    static func same(_ a: [Attention], _ b: [Attention]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            x.id == y.id && x.generation == y.generation && x.sessionID == y.sessionID && x.method == y.method && x.receivedAt == y.receivedAt
                && (x.method != codexAsked || jsonText(x.params) == jsonText(y.params))
        }
    }
}
