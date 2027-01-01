import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// A remote host the Mac shows beside its own (remote plan, step 6b): a name and the
/// command whose stdin and stdout speak the host API, such as
/// `coder ssh ws -- '~/.local/bin/ymuxd' connect` (docs/ymuxd.md). Host-local configuration,
/// kept in this Mac's settings.
public struct RemoteHostConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var command: String
    public var vsCodeRemote: String?
    public init(id: String = UUID().uuidString, name: String, command: String, vsCodeRemote: String? = nil) {
        self.id = id; self.name = name; self.command = command; self.vsCodeRemote = vsCodeRemote
    }
    /// The connect command for a Coder workspace; `<workspace>` is the part to fill in. The
    /// path is quoted: the command runs in this Mac's login shell, which would otherwise
    /// expand `~` to this Mac's home before `coder` passes it to the server.
    public static let commandTemplate = "coder ssh <workspace> -- '~/.local/bin/ymuxd' connect"
    /// A word after the first that starts with an unquoted `~/`: this Mac's shell expands it
    /// to this Mac's home, which doesn't exist on the server.
    public static func localTildeWarning(_ command: String) -> String? {
        let words = command.split(whereSeparator: \.isWhitespace).dropFirst()
        guard words.contains(where: { $0.hasPrefix("~/") || $0 == "~" }) else { return nil }
        return "This Mac's shell turns an unquoted ~ into this Mac's home folder. Quote the server's path, as in '~/.local/bin/ymuxd'."
    }
}

/// One connection's ends and how to end it (the connect command's process).
public struct RemoteLink: Sendable {
    public let connection: HostConnection
    public let stop: @Sendable () -> Void
    /// What the command wrote to stderr lately, for the offline reason.
    public let diagnostics: @Sendable () -> String
    public init(connection: HostConnection, stop: @escaping @Sendable () -> Void, diagnostics: @escaping @Sendable () -> String = { "" }) {
        self.connection = connection; self.stop = stop; self.diagnostics = diagnostics
    }
}

/// A remote `ymuxd`'s workspace, as a `WorkspaceHost` the Mac's pages show and act on
/// (docs/architecture.md, "Remote hosts").
///
/// It keeps one long-lived connection through the connect command, reconnecting with
/// backoff, and a `HostClient` on protocol 2. The client decodes and applies events off
/// the main actor; this host turns its cache into a `WorkspaceView` off the main actor
/// too, and swaps it in with one change notification, so a streaming remote host costs the
/// main thread one view swap per batch. While it's unreachable, the cache (also on disk,
/// so it survives a restart) shows read-only, and commands wait in the client's queue,
/// which sends them on reconnect with their request IDs.
/// What a remote host's small views show (its link line, the waiting commands), published
/// only when it changes: they mustn't redraw for every batch the host streams.
@MainActor public final class RemoteStatus: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()
    #endif
    public struct Value: Equatable {
        public var link: RemoteHost.Link = .offline(reason: nil)
        public var reachability: RemoteHost.Reachability = .offline
        public var connection = ""
        public var hello: HostAPI.HelloResult?
        public var usageLimits: HostAPI.UsageLimits?
        public var queue: [HostClient.Command] = []
        public var inFlight: String?
    }
    @Published public private(set) var value = Value()
    func update(_ next: Value) { if next != value { value = next } }
}

@MainActor public final class RemoteHost: WorkspaceHost {
    public private(set) var config: RemoteHostConfig
    public let client: HostClient
    /// The host's triggers as last read (`refreshTriggers`).
    var remoteTriggers: HostAPI.Triggers?
    /// The trigger links in the remote goals' requests when the triggers were last read.
    private var triggerMarks: [String]?
    public let changes = ObservableObjectPublisher()
    public private(set) lazy var viewRefresh: ViewRefresh = {
        let refresh = ViewRefresh()
        refresh.maxDelay = Self.remoteMaxDelay
        return refresh
    }()
    /// While the user types, a remote host's changes (its swap, its sidebar's rebuild and its
    /// pages' redraws) wait for the first pause in typing (`ViewRefresh.pause`, 0.25 s), and
    /// only typing with no pause at all for this long forces them (the app's own host: 2 s).
    /// Its own commands' confirmations don't wait.
    public static let remoteMaxDelay: TimeInterval = 10
    /// This Mac keeps the sidebar order of every host's goals (`SidebarOrder`, #278), so the
    /// projection reports goals that appear and goals that start needing you to the app,
    /// which records them in this Mac's order; this host's own order isn't used.
    public private(set) lazy var projection = WorkspaceProjection(host: self, goalsAdded: { [weak self] in self?.onGoalsAdded?() }) { [weak self] ids in
        guard let self else { return false }
        onEnteredNeedsYou?(ids.map { SidebarOrder.key(host: self.config.id, goal: $0) })
        return false
    }
    /// Goals appeared in the view (or it was first built).
    public var onGoalsAdded: (() -> Void)?
    /// Goals that just started needing you, as `SidebarOrder` keys.
    public var onEnteredNeedsYou: (([String]) -> Void)?
    /// A view from the host's data is in place, before its new posts notify (`LocalTaskRunner.watch`, #362).
    public var onViewApplied: (() -> Void)?
    public let liveOutput = LiveOutput()
    private var feedEpoch = 0
    private var inFlightFeedLoads: [String: Task<Void, Never>] = [:]
    private var heldFeedChanges: [String: [HostAPI.SessionFeedSnapshot]] = [:]
    public let modelCatalogChanges = ObservableObjectPublisher()
    public var agyModelCatalog: [HostAPI.Model] { hello?.supports(.agyHarness) == true ? lastSnapshot?.workspace?.agyCatalog ?? [] : [] }
    public var piModelCatalog: [HostAPI.Model] { hello?.supports(.piHarness) == true ? lastSnapshot?.workspace?.piCatalog ?? [] : [] }
    public private(set) var view: WorkspaceView { didSet { view.storage.state.tracking = tracking } }
    /// What the window's bodies read of `view` (`ViewTracking`).
    public private(set) lazy var tracking = ViewTracking(changes: changes) { [weak self] in self?.view }
    /// The host's data is here, from the cache or the host; before that the view is empty.
    public var hasWorkspace: Bool { lastSnapshot?.workspace != nil }

    public enum Link: Equatable, Sendable { case connecting, connected, offline(reason: String?) }
    /// Bodies that read it (`isConnected`, the capability checks) redraw on the host's changes (`ViewTracking`'s `.host`).
    public private(set) var link: Link { get { tracking.access(.host); return linkValue } set { linkValue = newValue } }
    private var linkValue: Link = .offline(reason: nil)
    /// The link as the app shows it (#290). A reconnect attempt after the link failed is still
    /// offline, so the sidebar's Remote hosts button doesn't flip on every retry in the backoff;
    /// only the first attempt after `start` or the user's Retry shows Connecting.
    public enum Reachability: Equatable, Sendable { case connected, connecting, offline }
    public var reachability: Reachability {
        switch link {
        case .connected: return .connected
        case .connecting: return failedSinceConnected ? .offline : .connecting
        case .offline: return .offline
        }
    }
    /// Whether this attempt retries after a failure (`reachability`), and is shown as offline.
    public var isRetrying: Bool { link == .connecting && failedSinceConnected }
    /// The state as the Remote hosts popover says it: "Connected", "Connecting…",
    /// "Offline · updated 10:42" (when this Mac last had the host's state), also while retrying.
    public var reachabilityText: String {
        switch reachability {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .offline: return Self.offlineText(updatedAt: updatedAt)
        }
    }
    /// The link failed since it was last connected (or since the user's Retry).
    private var failedSinceConnected = false
    /// When the cache last matched the host.
    public private(set) var updatedAt: Date?
    /// The host's hello: its name and ymux version.
    public private(set) var hello: HostAPI.HelloResult? { get { tracking.access(.host); return helloValue } set { helloValue = newValue } }
    private var helloValue: HostAPI.HelloResult?
    /// Commands waiting to reach the host, oldest first; editable until they start sending.
    public private(set) var queue: [HostClient.Command] { get { tracking.access(.host); return queueValue } set { queueValue = newValue } }
    private var queueValue: [HostClient.Command] = []
    public private(set) var inFlight: String?
    /// The link, hello and queue for small views, published only when they change.
    public let status = RemoteStatus()
    private func updateStatus() { status.update(RemoteStatus.Value(link: link, reachability: reachability, connection: view.connection, hello: hello, usageLimits: lastSnapshot?.workspace?.usageLimits, queue: queue, inFlight: inFlight)) }

    /// This Mac's own settings (appearance), under the host's behavior settings.
    let baseSettings: () -> Settings
    private let connector: @Sendable (String) throws -> RemoteLink
    private let cacheFile: URL?
    /// The folder of the cache file, which also holds the host's mirrored files (RemoteHostFiles.swift).
    var cacheDirectory: URL? { cacheFile?.deletingLastPathComponent() }
    private var running = false
    private var loop: Task<Void, Never>?
    private var wake: CheckedContinuation<Void, Never>?
    private var disconnected: CheckedContinuation<Void, Never>?
    private var current: RemoteLink?
    private var rebuilding = false, dirty = false
    /// Counts `localSettingsChanged` rebuilds, so a rebuild that began under the old settings
    /// doesn't put them back (#305).
    private var settingsGeneration = 0
    private var saveScheduled = false
    /// The last discussion entry seen for each goal. The first view establishes the baseline.
    private var seenEntries: [String: (id: String, createdAt: Date)]?
    private var watched: Set<String> = []
    private var loadingDiscussions: [String: Task<Void, Never>] = [:]
    /// The cache the current view was built from.
    private var lastSnapshot: HostClient.Snapshot?
    private var viewing: [String: Set<String>] = [:]
    private var markedSeen: [String: Date] = [:]
    // The client's own: drafts and what its replies said until the host confirms them.
    private var ledgerDrafts: [String: GoalLedgerDraft] = [:]
    private var newDraft = NewGoalDraft()
    /// New goal belongs to this Mac app, shared across hosts; nil for independent clients/tests.
    public private(set) weak var newGoalDraftOwner: Coordinator?
    private var pendingGoalDrafts: [String: NewGoalDraft] = [:]
    public func shareNewGoalDraft(with owner: Coordinator) throws {
        try owner.importNewGoalDraft(newDraft, hostName: config.name, directory: newGoalDraftDirectory(newDraft))
        newGoalDraftOwner = owner
    }
    /// Remote goal.create has no attachment upload contract. Preserve the draft instead
    /// of sending broken assets links, on old and current hosts alike.
    public func newGoalCreationBlocker(_ draft: NewGoalDraft) -> String? {
        if draft.spunOffFrom != nil, !canCreateSideGoal { return "Update ymux on \(config.name) to create side goals there." }
        guard draft.hasAttachments else { return nil }
        let options = draft.spunOffFrom == nil ? "Choose This Mac or remove" : "Remove"
        return "Attachments aren't sent to \(config.name) yet. \(options) the attachment links before creating the goal."
    }
    private var pendingReplies: [String: PendingReply] = [:]
    /// The user's own replies and new goals, by request ID, from queueing until the view
    /// shows them (an entry or goal with that ID): nothing waits for a pause in typing
    /// meanwhile. Each gives up after `echoLimit`.
    private var awaitingEcho: [String: Date] = [:]
    static let echoLimit: TimeInterval = 10
    private var pendingGoals: [String: HostAPI.NewGoal] = [:]
    struct PendingReply: Codable { var goalID: String; var text: String; var action: String? }
    private var agentPostListeners: [(UUID, (Goal, GoalLedgerEntry) -> Void)] = []
    private var clientListeners: [(UUID, (ClientEvent) -> Void)] = []
    /// Where a refused command's error goes: the client that acted (the app sets it).
    public var onCommandFailed: ((String) -> Void)?
    /// Refresh an open composer after a queued reply is refused, including edits typed meanwhile.
    public var onReplyDraftRestored: ((String) -> Void)?
    /// Recent rebuilds: the off-main build of a view, and the main-actor part of putting it in
    /// place (seconds), for the perf probe and tests.
    public private(set) var buildDurations: [TimeInterval] = []
    public private(set) var applyDurations: [TimeInterval] = []
    /// The longest a reconnect waits.
    public static let longestBackoff: TimeInterval = 60
    /// The model settings this connection last sent the host (#273); nil until it sends them.
    private var sentModels: ClientModelSettings?
    private var sentTerminalAppearance: HostAPI.TerminalAppearance?
    /// Guided review's own state (RemoteHostReview.swift).
    let reviewState = RemoteReviewState()

    /// What the cache file holds.
    struct Cache: Codable {
        var snapshot: HostClient.Snapshot
        var drafts: [String: GoalLedgerDraft]
        var newGoalDraft: NewGoalDraft
        var pendingReplies: [String: PendingReply]
        var pendingGoals: [String: HostAPI.NewGoal]
        var pendingGoalDrafts: [String: NewGoalDraft]?
    }

    public init(config: RemoteHostConfig, cacheDirectory: URL?, baseSettings: @escaping () -> Settings, connector: @escaping @Sendable (String) throws -> RemoteLink) {
        self.config = config; self.baseSettings = baseSettings; self.connector = connector
        cacheFile = cacheDirectory?.appendingPathComponent("\(config.id).json")
        var restored: Cache?
        if let cacheFile, let data = try? Data(contentsOf: cacheFile) { restored = try? JSONDecoder.cache.decode(Cache.self, from: data) }
        client = restored.map { HostClient(restoring: $0.snapshot, timeout: 30) } ?? HostClient(timeout: 30)
        if let restored {
            ledgerDrafts = restored.drafts; newDraft = restored.newGoalDraft; pendingReplies = restored.pendingReplies; pendingGoals = restored.pendingGoals
            pendingGoalDrafts = restored.pendingGoalDrafts ?? [:]
            helloValue = restored.snapshot.hello; updatedAt = restored.snapshot.updatedAt; queueValue = restored.snapshot.queue
            reported = Set(restored.snapshot.outcomes.keys).subtracting(pendingGoalDrafts.keys)
        }
        lastSnapshot = restored?.snapshot
        view = Self.build(restored?.snapshot, settings: baseSettings(), connected: false, offline: Self.offlineText(updatedAt: restored?.snapshot.updatedAt), pendingGoals: pendingGoals, localTaskChoices: localTaskChoices)
        view.storage.state.tracking = tracking
        seenEntries = nil
        let host = self
        Task {
            await client.setOnChange { Task { @MainActor in host.clientChanged() } }
            await client.setOnSessionFeed { snapshot in
                Task { @MainActor in host.feedChanged(snapshot) }
            }
        }
    }

    /// The editor target is Mac-local and doesn't change the host connection.
    public func updateVSCodeRemote(_ value: String?) { config.vsCodeRemote = value }

    // MARK: Connection

    /// Starts connecting, and keeps reconnecting with backoff until `stop`.
    public func start() {
        guard !running else { return }
        running = true
        loop = Task { [weak self] in await self?.connectLoop() }
    }
    public func stop() {
        running = false; loop?.cancel(); loop = nil
        let snoozes = inboxSnoozes.values
        inboxSnoozes.removeAll()
        for snooze in snoozes { snooze(.failure(YmuxError.message("The goal's host was removed"))) }
        let answers = answering.values
        answering.removeAll()
        for answer in answers { answer.resume(throwing: YmuxError.message("The agent's host was removed")) }
        current?.stop(); current = nil
        for task in inFlightFeedLoads.values { task.cancel() }
        inFlightFeedLoads.removeAll(); heldFeedChanges = [:]
        feedEpoch += 1
        wake?.resume(); wake = nil
        disconnected?.resume(); disconnected = nil
        Task { await client.disconnect() }
        setLink(.offline(reason: nil))
    }
    /// Tries again now instead of waiting out the backoff. The attempt shows as Connecting.
    public func reconnectNow() {
        if failedSinceConnected, link != .connected { failedSinceConnected = false; updateStatus() }
        wake?.resume(); wake = nil
    }

    private func connectLoop() async {
        var delay: TimeInterval = 1
        while running, !Task.isCancelled {
            setLink(.connecting)
            var reason: String?
            let connectedAt = Date()
            do {
                let remote = try connector(config.command)
                current = remote
                let initialAppearance = HostAPI.TerminalAppearance(background: baseSettings().workspaceTheme.terminal)
                do {
                    try await client.connect(remote.connection, client: "ymux Mac", protocols: [2, 1], features: [.goalDeniedCalls], terminalAppearance: initialAppearance)
                    guard await client.protocolVersion >= 2 else { throw YmuxError.message("This host's ymuxd is too old for the Mac app; update it in Settings → Remote Hosts") }
                } catch {
                    let detail = remote.diagnostics().trimmingCharacters(in: .whitespacesAndNewlines)
                    remote.stop(); current = nil
                    throw detail.isEmpty ? error : YmuxError.message(String(detail.suffix(300)))
                }
                hello = await client.snapshot().hello
                failedSinceConnected = false
                // The host follows this Mac's Settings → Models (#273); each connection sends them once.
                sentModels = nil
                sentTerminalAppearance = initialAppearance
                // Settings changed during the handshake must reach the host before a
                // connection observer creates new work. Re-read after each suspension.
                while running {
                    let settings = baseSettings()
                    await syncTerminalAppearance(settings)
                    await syncFreshLeadDefault(settings.newBackgroundGoalThreshold)
                    let current = baseSettings()
                    if settings.workspaceTheme.terminal == current.workspaceTheme.terminal,
                       settings.newBackgroundGoalThreshold == current.newBackgroundGoalThreshold { break }
                }
                loseAllowedCalls()
                feedEpoch += 1
                setLink(.connected)
                syncReviewPresence()
                syncModelSettings(baseSettings().modelsForRemoteHost(config.id))
                await withCheckedContinuation { continuation in
                    if case .connected = link { disconnected = continuation } else { continuation.resume() }
                }
                let detail = remote.diagnostics().trimmingCharacters(in: .whitespacesAndNewlines)
                remote.stop(); current = nil
                reason = detail.isEmpty ? "The connection closed" : String(detail.suffix(300))
                // A connection that lasted a while starts the backoff over.
                if Date().timeIntervalSince(connectedAt) > 30 { delay = 1 }
            } catch { reason = error.localizedDescription }
            guard running else { break }
            failedSinceConnected = true
            setLink(.offline(reason: reason))
            await withCheckedContinuation { continuation in
                wake = continuation
                let wait = delay
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    self?.wake?.resume(); self?.wake = nil
                }
            }
            delay = min(delay * 2, Self.longestBackoff)
        }
    }
    /// Sends this Mac's model settings to the host when they differ from what this connection
    /// last sent (#273). An older ymuxd without `.modelSettings` keeps its own. A failed send
    /// is tried again on the next change or connection.
    public func syncModelSettings(_ models: ClientModelSettings) {
        guard link == .connected, models != sentModels else { return }
        sentModels = models
        var wire = HostWorkspaceMapping.modelSettings(models)
        if hello?.supports(.agyHarness) != true {
            wire.enabledAgy = nil; wire.disabled.removeAll { $0.provider == "agy" }
            if wire.defaultModel?.provider == "agy" { wire.defaultModel = nil }
        }
        if hello?.supports(.piHarness) != true {
            wire.enabledPi = nil; wire.disabled.removeAll { $0.provider == "pi" }
            if wire.defaultModel?.provider == "pi" { wire.defaultModel = nil }
        }
        Task { [weak self, client] in
            do { try await client.setModelSettings(wire) }
            catch { if self?.sentModels == models { self?.sentModels = nil } }
        }
    }
    /// Send the current default only. Never replay old preferences from an offline queue.
    public func syncFreshLeadDefault(_ threshold: Int) async {
        do { try await client.setFreshLeadDefault(threshold) }
        catch { NSLog("ymux: failed to sync the fresh lead default, will retry on reconnect") }
    }

    /// Ephemeral state, sent on every connection and theme change. No offline queue can
    /// replay an obsolete theme; a reconnect reads this Mac's current settings instead.
    private func syncTerminalAppearance(_ settings: Settings) async {
        let next = HostAPI.TerminalAppearance(background: settings.workspaceTheme.terminal)
        guard next != sentTerminalAppearance else { return }
        sentTerminalAppearance = next
        do { try await client.setTerminalAppearance(next) }
        catch { if sentTerminalAppearance == next { sentTerminalAppearance = nil } }
    }

    private func setLink(_ value: Link) {
        guard link != value else { return }
        link = value
        updateStatus()
        clientChanged()
    }

    // MARK: The view

    /// The client's cache changed (or the connection did): rebuilds the view off the main
    /// actor, at most one at a time; changes meanwhile get one more rebuild after it.
    private func clientChanged() {
        guard !rebuilding else { dirty = true; return }
        rebuilding = true
        Task { @MainActor in
            repeat {
                // While the user types (anywhere in the app, a remote goal's reply box included),
                // changes wait, as the local sidebar does (#121): one swap at the first pause in
                // typing (`ViewRefresh.pause`, a quarter second without a key), or after
                // `remoteMaxDelay` of typing without any pause. Never while the user's own
                // command waits for the host: its confirmation shows at once.
                let waitingSince = Date()
                while viewRefresh.typing, queue.isEmpty, awaitingEcho.isEmpty, Date().timeIntervalSince(waitingSince) < viewRefresh.maxDelay {
                    try? await Task.sleep(nanoseconds: UInt64(ViewRefresh.pause / 5 * 1_000_000_000))
                }
                dirty = false
                let state = await client.state()
                if !state.connected, case .connected = link { link = .offline(reason: nil); disconnected?.resume(); disconnected = nil }
                let settings = baseSettings(), generation = settingsGeneration, pending = pendingGoals, linkNow = link, choices = localTaskChoices, allowed = allowing, name = config.name
                let offline = Self.offlineLine(linkNow, state.snapshot)
                let box = await Task.detached(priority: .userInitiated) {
                    let start = ProcessInfo.processInfo.systemUptime
                    let view = Self.build(state.snapshot, settings: settings, connected: linkNow == .connected, offline: offline, pendingGoals: pending, localTaskChoices: choices, allowing: allowed, hostName: name)
                    return ViewBox(view, took: ProcessInfo.processInfo.systemUptime - start)
                }.value
                // This Mac's appearance changed meanwhile (#305), or the user allowed a call (#477) or chose
                // what to do with a request (#333): build again with it. Applied, this view would show the
                // old choice until the host's next change.
                if generation != settingsGeneration || allowed != allowing || choices != localTaskChoices { dirty = true; continue }
                let start = ProcessInfo.processInfo.systemUptime
                apply(box.view, state)
                record(&buildDurations, box.took); record(&applyDurations, ProcessInfo.processInfo.systemUptime - start)
            } while dirty
            rebuilding = false
        }
    }

    private func record(_ list: inout [TimeInterval], _ value: TimeInterval) { list.append(value); if list.count > 2000 { list.removeFirst(1000) } }
    private func apply(_ next: WorkspaceView, _ state: HostClient.State) {
        let previousSeen = seenEntries
        let previousPi = piModelCatalog, previousAgy = agyModelCatalog
        let previousView = view
        changes.send()
        view = next
        let removedReviews = removeDeletedReviews(previous: previousView)
        if !removedReviews.isEmpty {
            HostReviewMapping.GuideCache.shared.remove(guideIDs: removedReviews)
            for (_, listener) in clientListeners { listener(.reviewsDeleted(removedReviews)) }
        }
        lastSnapshot = state.snapshot
        updatedAt = state.snapshot.updatedAt; queue = state.snapshot.queue; inFlight = state.inFlight
        if let hello = state.snapshot.hello { self.hello = hello }
        if previousPi != piModelCatalog || previousAgy != agyModelCatalog { modelCatalogChanges.send() }
        // A proposal adds a request with its card's link and a decision removes it: read the
        // triggers again then, so the pending count and the Triggers tab follow.
        let marks = HostAPI.triggerRequests((next.state.goals ?? []).flatMap(\.humanActions))
        if marks != triggerMarks { triggerMarks = marks; Task { try? await refreshTriggers() } }
        settleCommands(state.snapshot.outcomes)
        settleAllowedCalls()
        settleEchoes(next, outcomes: state.snapshot.outcomes)
        updateStatus()
        // Before the posts below notify: a trusted goal's new request starts here without asking (#362),
        // so its line isn't a request for the user.
        onViewApplied?()
        // The recent discussion can stay at its size limit while new entries arrive. Track
        // the last entry's ID as well as its time, since multiple entries can share a timestamp.
        var now: [String: (id: String, createdAt: Date)] = [:]
        for goal in next.state.goals ?? [] {
            guard let entries = goal.ledgerEntries, let latest = entries.last else { continue }
            now[goal.id] = (latest.id, latest.createdAt)
            guard let previousSeen, link == .connected, previousSeen[goal.id]?.id != latest.id else { continue }
            let since = previousSeen[goal.id]
            for entry in entries.reversed() {
                if let since, entry.id == since.id || entry.createdAt < since.createdAt { break }
                let agentPost = GoalNotification.isAgentPost(entry) && (entry.kind == "message" || entry.kind == GoalNotification.localTaskKind)
                if agentPost || GoalNotification.isBackgroundAlert(entry) { for (_, listener) in agentPostListeners { listener(goal, entry) } }
            }
        }
        seenEntries = now
        scheduleSave()
    }


    /// What the user chose on this Mac for this host's requests whose call hasn't been answered yet
    /// (`LocalTaskRunner` sets it): the view shows them as chosen, so a declined request stops
    /// counting as needing the user while the host is unreachable (#333).
    public var localTaskChoices: [String: LocalTaskChoice] = [:] {
        didSet {
            guard localTaskChoices != oldValue else { return }
            changes.send()
            view = build(baseSettings(), offline: Self.offlineLine(link, lastSnapshot))
        }
    }

    /// The denied calls that the user allowed here, by the call's ID, until the host's data shows
    /// what became of them (#477, RemoteHostDeniedCalls.swift).
    var allowing: [String: PendingAllow] = [:] {
        didSet {
            guard allowing != oldValue else { return }
            changes.send()
            view = build(baseSettings(), offline: Self.offlineLine(link, lastSnapshot))
        }
    }
    /// The host's workspace as it last sent it, without this Mac's changes to the view.
    var workspaceData: HostAPI.Workspace? { lastSnapshot?.workspace }
    /// The view of the last state, now.
    private func build(_ settings: Settings, offline: String?) -> WorkspaceView {
        Self.build(lastSnapshot, settings: settings, connected: link == .connected, offline: offline, pendingGoals: pendingGoals, localTaskChoices: localTaskChoices, allowing: allowing, hostName: config.name)
    }

    /// This Mac's settings changed (#305). A remote view carries this Mac's appearance (theme,
    /// text sizes, discussion width) under the host's behavior settings, and a remote goal's
    /// pages render from it, so an appearance change rebuilds the view from the last state at
    /// once, as a local page redraws, instead of at the host's next change (never, offline).
    /// `settings` is the new value: `@Published` sends it before storing it.
    public func localSettingsChanged(_ settings: Settings) {
        if link == .connected { Task { await syncTerminalAppearance(settings) } }
        guard settings.clientAppearance != view.state.settings.clientAppearance else { return }
        settingsGeneration += 1
        changes.send()
        view = build(settings, offline: Self.offlineLine(link, lastSnapshot))
    }

    /// The connection line a view shows instead of the host's own; nil while connected.
    private static func offlineLine(_ link: Link, _ snapshot: HostClient.Snapshot?) -> String? {
        switch link {
        case .connected: nil
        case .connecting: snapshot?.workspace == nil ? "Connecting…" : offlineText(updatedAt: snapshot?.updatedAt, connecting: true)
        case .offline: offlineText(updatedAt: snapshot?.updatedAt)
        }
    }

    nonisolated static func offlineText(updatedAt: Date?, connecting: Bool = false) -> String {
        let prefix = connecting ? "Connecting" : "Offline"
        guard let updatedAt else { return prefix + " · not loaded yet" }
        return prefix + " · updated " + updatedAt.formatted(date: Calendar.current.isDateInToday(updatedAt) ? .omitted : .numeric, time: .shortened)
    }

    /// The view of a cache: the workspace, each watched goal's whole discussion, and the
    /// goals this client created that the host hasn't confirmed yet.
    nonisolated static func build(_ snapshot: HostClient.Snapshot?, settings: Settings, connected: Bool, offline: String?, pendingGoals: [String: HostAPI.NewGoal],
                                  localTaskChoices: [String: LocalTaskChoice] = [:], allowing: [String: PendingAllow] = [:], hostName: String = "") -> WorkspaceView {
        var workspace = snapshot?.workspace ?? HostAPI.Workspace(
            revision: 0, host: HostAPI.HostStatus(connection: "Disconnected", connectionDetail: "", codexConnected: false, claudeInstalled: false, draining: false, busy: false,
                                                  restoringSessionIDs: [], waitingSessionIDs: [], claudeStartProblems: [:], claudeBackgroundTasks: [:], restorationStatus: nil),
            settings: HostAPI.WorkspaceSettings(metaProject: "", quickChatProjectID: nil, defaultModel: nil), goals: [], sessions: [], goalOrder: [], pinnedSessions: [:],
            projects: [], projectIcons: [:], attention: [], models: [])
        let known = Set(workspace.goals.map(\.id))
        for (id, goal) in pendingGoals.sorted(by: { $0.key < $1.key }) where !known.contains(id) {
            var placeholder = HostAPI.WorkspaceGoal(
                id: id, managerID: "", automaticOwner: true, ownerModel: nil, ownerSetupError: "Waiting to send", parentGoalID: nil, requiresHumanCompletion: true,
                title: goal.title, detail: goal.detail, humanActions: goal.workState == "human" ? [goal.humanAction ?? ""].filter { !$0.isEmpty } : [], projectIDs: goal.projectIDs,
                newProjectRequested: goal.newProject == true, workState: goal.workState ?? "agent",
                artifacts: [], checks: [], completionEvidence: "", coordinatorResult: nil, status: "active", completedAt: nil, snoozedUntil: nil, unseenUpdateAt: nil,
                unseenReplyAt: nil, starred: false, revision: 0, updatedAt: Date(), reviewState: "none", reviewReason: "", discussionTotal: 0, recentEntries: [])
            placeholder.spunOffFrom = goal.spunOffFrom
            workspace.goals.append(placeholder)
            workspace.goalOrder.insert(id, at: 0)
        }
        // What the user chose on this Mac for a request, until the host's answer arrives (#333).
        if !localTaskChoices.isEmpty {
            for g in workspace.goals.indices where workspace.goals[g].localTasks?.contains(where: { localTaskChoices[$0.id] != nil }) == true {
                for t in workspace.goals[g].localTasks!.indices {
                    guard let choice = localTaskChoices[workspace.goals[g].localTasks![t].id] else { continue }
                    choice.apply(to: &workspace.goals[g].localTasks![t])
                }
            }
        }
        // What the user allowed on this Mac, until the host's data shows it (#477).
        for g in allowing.isEmpty ? 0..<0 : workspace.goals.indices {
            for (action, link) in workspace.goals[g].deniedCallLinks ?? [:] {
                guard let pending = allowing[link.id] else { continue }
                var link = link
                pending.apply(to: &link, connected: connected, host: hostName)
                workspace.goals[g].deniedCallLinks?[action] = link
            }
        }
        let discussions = (snapshot?.discussions ?? [:]).mapValues { Array($0.entries.reversed()) }
        return HostWorkspaceMapping.view(workspace, discussions: discussions, settings: settings, connected: connected, offline: offline)
    }

    // MARK: Cache file

    private func scheduleSave() {
        guard cacheFile != nil, !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await self?.save()
        }
    }
    /// Writes the cache now, off the main actor.
    public func save() async {
        saveScheduled = false
        guard let cacheFile else { return }
        let cache = Cache(snapshot: await client.snapshot(), drafts: ledgerDrafts, newGoalDraft: newDraft, pendingReplies: pendingReplies, pendingGoals: pendingGoals, pendingGoalDrafts: pendingGoalDrafts)
        await Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder.cache.encode(cache) else { return }
            try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? data.write(to: cacheFile, options: .atomic)
        }.value
    }
    /// Removes the cache file (the host was removed from Settings).
    public func forget() {
        stop()
        if let cacheFile { try? FileManager.default.removeItem(at: cacheFile) }
    }

    // MARK: Commands

    private func enqueue(_ command: HostClient.Command) {
        switch command {
        case .reply, .replyToAction, .completeAction, .create: awaitingEcho[command.requestID] = Date()
        default: break
        }
        let client = self.client
        Task { await client.send(command) }
        // Show it as waiting now; the client's next change confirms the queue.
        if !queue.contains(where: { $0.requestID == command.requestID }) { queue.append(command); changes.send(); updateStatus() }
    }
    /// Commands the host answered. A refused reply's text goes back to the goal's draft;
    /// every refusal is told to the client that acted (`onCommandFailed`), once.
    private func settleCommands(_ outcomes: [String: HostClient.Outcome]) {
        for (id, outcome) in outcomes where !reported.contains(id) {
            reported.insert(id)
            if reviewState.awaited.remove(id) != nil { continue }
            if let answer = answering.removeValue(forKey: id) {
                switch outcome {
                case .done(let result): answer.resume(returning: result)
                case .failed(let failure): answer.resume(throwing: YmuxError.message("\(config.name): \(failure.message)"))
                }
                continue
            }
            if let snooze = inboxSnoozes.removeValue(forKey: id) {
                switch outcome {
                case .done: snooze(.success(()))
                case .failed(let failure): snooze(.failure(YmuxError.message("\(config.name): \(failure.message)")))
                }
                continue
            }
            let reply = pendingReplies.removeValue(forKey: id), goal = pendingGoals.removeValue(forKey: id)
            let submittedDraft = pendingGoalDrafts.removeValue(forKey: id)
            if case .done = outcome, let submittedDraft {
                do {
                    if let owner = newGoalDraftOwner { try owner.consumeNewGoalDraft(submittedDraft) }
                    else if newDraft == submittedDraft { newDraft = NewGoalDraft() }
                } catch { onCommandFailed?("The goal was created, but its draft could not be cleared: \(error.localizedDescription)") }
            }
            guard case .failed(let failure) = outcome else { continue }
            askedToClose[id] = nil
            if let reply {
                var draft = ledgerDrafts[reply.goalID] ?? GoalLedgerDraft()
                draft.text = draft.text.isEmpty ? reply.text : reply.text + "\n\n" + draft.text
                if draft.action == nil { draft.action = reply.action }
                ledgerDrafts[reply.goalID] = draft
                scheduleSave()
                onReplyDraftRestored?(reply.goalID)
                onCommandFailed?("\(config.name) didn't take your reply: \(failure.message) It's back in the reply box.")
            } else if let goal {
                onCommandFailed?("\(config.name) didn't create “\(goal.title)”: \(failure.message)")
            } else {
                onCommandFailed?("\(config.name): \(failure.message)")
            }
        }
    }
    /// Own commands the view now shows (or that failed, or waited too long) stop holding off the wait.
    private func settleEchoes(_ view: WorkspaceView, outcomes: [String: HostClient.Outcome]) {
        guard !awaitingEcho.isEmpty else { return }
        let goals = view.state.goals ?? []
        for (id, since) in awaitingEcho {
            let shown = goals.contains { $0.id == id && $0.ownerSetupError != "Waiting to send" } || goals.contains { $0.ledgerEntries?.contains { $0.id == id } == true }
            var failed = false
            if case .failed? = outcomes[id] { failed = true }
            if shown || failed || Date().timeIntervalSince(since) > Self.echoLimit { awaitingEcho[id] = nil }
        }
    }
    private var askedToClose: [String: (goalID: String, at: Date)] = [:]
    private var inboxSnoozes: [String: InboxSession.SnoozeCompletion] = [:]
    /// Answers to agents' requests on their way, by command.
    private var answering: [String: CheckedContinuation<HostAPI.CommandResult, Error>] = [:]
    /// Outcomes already handled, including those restored from the cache.
    private var reported: Set<String> = []

    /// Edits a reply that hasn't started sending.
    public func editQueued(_ requestID: String, text: String) {
        guard let command = queue.first(where: { $0.requestID == requestID }) else { return }
        let edited: HostClient.Command
        switch command {
        case .reply(var p): p.text = text; edited = .reply(p)
        case .replyToAction(var p): p.text = text; edited = .replyToAction(p)
        case .create(var p): p.title = text; edited = .create(p)
        default: return
        }
        let client = self.client
        Task { try? await client.edit(edited); await MainActor.run { self.clientChanged() } }
        if case .reply(let p) = edited { pendingReplies[requestID]?.text = p.text }
        if case .replyToAction(let p) = edited { pendingReplies[requestID]?.text = p.text }
        if case .create(let p) = edited { pendingGoals[requestID] = p }
    }
    /// Deletes a command that hasn't started sending.
    public func removeQueued(_ requestID: String) {
        awaitingEcho[requestID] = nil
        let client = self.client
        pendingReplies[requestID] = nil; pendingGoals[requestID] = nil
        queue.removeAll { $0.requestID == requestID }; changes.send(); updateStatus()
        Task {
            if (try? await client.remove(requestID)) != nil {
                let progress = await client.progress(of: requestID)
                if progress.outcome == nil, let snooze = inboxSnoozes.removeValue(forKey: requestID) {
                    snooze(.failure(YmuxError.message("Snooze was removed from the waiting list")))
                }
                if progress.outcome == nil { answering.removeValue(forKey: requestID)?.resume(throwing: YmuxError.message("Your answer was removed from the waiting list")) }
            }
            clientChanged()
        }
    }
    /// The goal a queued command acts on, and the text it shows.
    public static func describe(_ command: HostClient.Command) -> (goalID: String?, title: String, text: String) {
        switch command {
        case .reply(let p): (p.goalID, "Reply", p.text)
        case .replyToAction(let p): (p.goalID, "Reply to a request", p.text)
        case .completeAction(let p): (p.goalID, "Mark done", p.action)
        case .create(let p): (p.requestID, "New goal", p.title)
        case .markSeen(let p, _): (p.goalID, "Mark seen", "")
        case .answer: (nil, "Answer", "")
        case .setStatus(let p): (p.goalID, "Status", p.status)
        case .runScheduledGoal(let p): (p.requestID, "Run scheduled goal", "")
        case .setStarred(let p): (p.goalID, p.starred ? "Star" : "Unstar", "")
        case .setBackground(let p): (p.goalID, p.background ? "Move to Background" : "Move out of Background", "")
        case .dismissBackgroundProblem(let p): (p.goalID, "Dismiss background problem", "")
        case .setFreshLead(let p):
            if let threshold = p.threshold { (p.goalID, "Fresh lead threshold", ContextUsage.label(threshold)) }
            else { (p.goalID, p.on == true ? "Start a fresh lead when idle" : "Keep the lead when idle", "") }
        case .setGroup(let p): (p.goalID, p.groupID == nil ? "Remove from Group" : "Move to Group", "")
        case .review(let p): describeReview(p)
        case .messageManager(let p): (nil, "Message the goal manager", p.text)
        case .clearManager: (nil, "Clear the goal manager", "")
        }
    }

    static func unavailable(_ what: String) -> YmuxError { YmuxError.message("\(what) isn't available for a remote host in this version") }
}

/// A view crossing from the builder's task to the main actor; nothing else holds it.
private struct ViewBox: @unchecked Sendable { let view: WorkspaceView; let took: TimeInterval; init(_ view: WorkspaceView, took: TimeInterval = 0) { self.view = view; self.took = took } }

extension JSONEncoder {
    static var cache: JSONEncoder { HostJSON.encoder() }
}
extension JSONDecoder {
    static var cache: JSONDecoder { HostJSON.decoder() }
}

// MARK: WorkspaceHost

extension RemoteHost: WorkspaceClientHints, WorkspaceFeedback, WorkspaceGoalActions, WorkspaceDiscussionActions, WorkspaceAgentActions, WorkspaceReviewActions,
                      WorkspaceScheduleActions, WorkspaceTriggerActions, WorkspaceDrafts, WorkspaceChats, WorkspaceLocalFiles, WorkspacePreferences {
    // Client hints.
    public func addClientListener(client: String, _ listener: @escaping (ClientEvent) -> Void) -> UUID { let token = UUID(); clientListeners.append((token, listener)); return token }
    public func removeClientListener(_ token: UUID) { clientListeners.removeAll { $0.0 == token } }
    /// A goal shown on a client: its whole discussion is fetched and kept current, and its
    /// new posts are marked seen, as opening it on the host does.
    public func reportViewing(client id: String, goals: Set<String>, reviews: Set<String>) {
        viewing[id] = goals
        let shown = viewing.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        for goalID in shown { watch(goalID) }
        for goalID in shown {
            guard let goal = view.state.goals?.first(where: { $0.id == goalID }), let unseen = goal.unseenUpdateAt, markedSeen[goalID] != unseen, link == .connected else { continue }
            markedSeen[goalID] = unseen
            enqueue(.markSeen(HostAPI.GoalRef(goalID: goalID), requestID: UUID().uuidString))
        }
        reviewsViewed(client: id, reviews)
    }
    /// Fetches a goal's whole discussion and keeps it current (its page is open).
    public func watch(_ goalID: String) {
        guard !watched.contains(goalID) else { return }
        watched.insert(goalID)
        let client = self.client
        loadingDiscussions[goalID] = Task { [weak self] in
            try? await client.watch(goalID)
            self?.loadingDiscussions[goalID] = nil
        }
    }

    /// A link can arrive before the watched discussion, or reach past its usual cache limit.
    public func loadEntry(_ entryID: String, in goalID: String) async {
        watch(goalID)
        await loadingDiscussions[goalID]?.value
        // HostClient evicts older watches after 50 goals, even if we've shown the goal before.
        if !Task.isCancelled, link == .connected, await client.discussions[goalID] == nil {
            try? await client.watch(goalID)
        }
        guard await client.loadThrough(entryID, in: goalID), !Task.isCancelled else { return }
        await awaitWorkspaceEcho { Task.isCancelled || $0.goalLedger(goalID).contains { $0.id == entryID } }
    }
    public var prioritizedSessionIDs: [String] { get { [] } set {} }
    public func addAgentPostListener(_ listener: @escaping (Goal, GoalLedgerEntry) -> Void) -> UUID { let token = UUID(); agentPostListeners.append((token, listener)); return token }
    public func removeAgentPostListener(_ token: UUID) { agentPostListeners.removeAll { $0.0 == token } }

    // Feedback: the host's own problems (none to show here: the sidebar shows its link).
    public var errorMessage: String? { get { nil } set {} }

    // Goal actions.
    public func setGoalStatus(_ id: String, status: String, until: Date?, now: Date) throws {
        let requestID = UUID().uuidString
        askedToClose = askedToClose.filter { $0.value.goalID != id }
        if status == "done" { askedToClose[requestID] = (id, Date()) }
        enqueue(.setStatus(HostAPI.GoalStatusChange(goalID: id, status: status, until: until, requestID: requestID)))
    }
    /// Queues Snooze through the normal host command and finishes when the host answers.
    public func snoozeInboxGoal(_ id: String, until: Date, completion: @escaping InboxSession.SnoozeCompletion) {
        guard running else { completion(.failure(YmuxError.message("The goal's host is unavailable"))); return }
        let requestID = UUID().uuidString
        inboxSnoozes[requestID] = { [weak self] result in
            guard case .success = result, let self else { completion(result); return }
            Task {
                await self.awaitWorkspaceEcho { $0.state.goals?.first(where: { $0.id == id })?.status != "active" }
                completion(result)
            }
        }
        enqueue(.setStatus(HostAPI.GoalStatusChange(goalID: id, status: "snoozed", until: until, requestID: requestID)))
    }
    /// Whether the user asked this host, from here and within the last minute, to close the goal:
    /// the goal's change can arrive before the discussion entry that says who closed it (#380).
    public func wasJustClosedHere(_ goalID: String, now: Date = Date()) -> Bool {
        askedToClose.values.contains { $0.goalID == goalID && now.timeIntervalSince($0.at) < 60 } && view.state.goals?.first { $0.id == goalID }?.status == "done"
    }
    public func agentsRunning(finishing goalID: String) -> [Session] { view.agentsRunning(finishing: goalID) }
    /// The host stops the agents running when the command arrives, which may differ
    /// from the ones this snapshot shows.
    @discardableResult public func markGoalDone(_ id: String, stopAgents: Bool, now: Date) throws -> [String] {
        let running = stopAgents ? agentsRunning(finishing: id).map(\.id) : []
        // An older host would ignore the field and leave them running.
        if !running.isEmpty, hello?.supports(.goalStopAgents) != true {
            throw YmuxError.message("Update ymux on \(config.name) to stop its agents from here. Nothing was changed.")
        }
        let requestID = UUID().uuidString
        askedToClose[requestID] = (id, Date())
        enqueue(.setStatus(HostAPI.GoalStatusChange(goalID: id, status: "done", requestID: requestID, stopAgents: running.isEmpty ? nil : true)))
        return running
    }
    public func setGoalStarred(_ id: String, _ starred: Bool) {
        enqueue(.setStarred(HostAPI.GoalStar(goalID: id, starred: starred, requestID: UUID().uuidString)))
    }
    /// An older host doesn't know the method, so this says so rather than queuing it.
    public func setGoalBackground(_ id: String, _ background: Bool, now: Date) throws {
        guard hello?.supports(.goalBackground) == true else { throw YmuxError.message("Update ymux on \(config.name) to move its goals into or out of the background. Nothing was changed.") }
        enqueue(.setBackground(HostAPI.GoalBackground(goalID: id, background: background, requestID: UUID().uuidString)))
    }
    public var canDismissBackgroundProblems: Bool { tracking.access(.host); return hello?.supports(.goalBackgroundDismiss) == true }
    @discardableResult public func dismissBackgroundProblem(_ rootID: String, key: String) throws -> Bool {
        guard canDismissBackgroundProblems else { throw YmuxError.message("Update ymux on \(config.name) to dismiss its background problems.") }
        guard !queue.contains(where: {
            if case .dismissBackgroundProblem(let p) = $0 { return p.goalID == rootID && p.key == key }
            return false
        }) else { return false }
        enqueue(.dismissBackgroundProblem(HostAPI.BackgroundProblemDismissal(goalID: rootID, key: key, requestID: UUID().uuidString)))
        return true
    }
    public var canSetGoalFreshLead: Bool { hello?.supports(.goalFreshLead) == true }
    public var canSetGoalFreshLeadThreshold: Bool { canSetGoalFreshLead && hello?.supports(.goalFreshLeadThreshold) == true }
    public func setGoalFreshLead(_ id: String, _ on: Bool?, threshold: Int?) throws {
        guard canSetGoalFreshLead, threshold == nil || canSetGoalFreshLeadThreshold else { throw YmuxError.message("Update ymux on \(config.name) to choose when its goals get a fresh lead. Nothing was changed.") }
        guard on != nil || threshold != nil else { throw YmuxError.message("Choose a fresh lead setting or threshold") }
        if let threshold { _ = try Goal.validatedFreshLeadThreshold(threshold) }
        enqueue(.setFreshLead(HostAPI.GoalFreshLead(goalID: id, on: on, threshold: threshold, requestID: UUID().uuidString)))
    }
    public func markGoalUpdatesSeen(_ id: String) {
        guard view.state.goals?.first(where: { $0.id == id })?.unseenUpdateAt != nil else { return }
        enqueue(.markSeen(HostAPI.GoalRef(goalID: id), requestID: UUID().uuidString))
    }
    @discardableResult public func createGoal(title: String, detail: String, projectIDs: [String], workState: GoalWorkState, humanAction: String, modelChoice: ModelChoice?, newProject: Bool, consumingDraft: NewGoalDraft?, id: String?) throws -> Goal {
        if consumingDraft?.spunOffFrom != nil, !canCreateSideGoal {
            throw YmuxError.message("Update ymux on \(config.name) to create side goals there.")
        }
        if modelChoice?.provider == .agy, hello?.supports(.agyHarness) != true { throw YmuxError.message("Update ymux on \(config.name) to create Antigravity goals. Nothing was created.") }
        if modelChoice?.provider == .pi, hello?.supports(.piHarness) != true { throw YmuxError.message("Update ymux on \(config.name) to create Pi goals. Nothing was created.") }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw YmuxError.message("Give the goal a title") }
        let action = humanAction.trimmingCharacters(in: .whitespacesAndNewlines)
        if workState == .human {
            // An older host would ignore it and start the lead (#282).
            guard canStartGoalWithUserAction else { throw YmuxError.message("Update ymux on \(config.name) to go first on a goal there (Settings → Remote Hosts). Nothing was created.") }
            guard !action.isEmpty else { throw YmuxError.message("Write what you need to do first") }
        } else if workState != .agent { throw YmuxError.message("A new goal starts with the lead or with you") }
        let requestID = id ?? UUID().uuidString
        let goal = HostAPI.NewGoal(title: trimmed, detail: detail, projectIDs: projectIDs, model: modelChoice?.id, newProject: newProject ? true : nil, requestID: requestID,
                                   workState: workState == .human ? "human" : nil, humanAction: workState == .human ? action : nil,
                                   spunOffFrom: consumingDraft?.spunOffFrom)
        pendingGoals[requestID] = goal
        if let consumingDraft { pendingGoalDrafts[requestID] = consumingDraft }
        enqueue(.create(goal))
        // At once, so the page that opens it next finds it.
        changes.send()
        view = build(baseSettings(), offline: view.connection == "Connected" ? nil : view.connection)
        clientChanged()
        var made = Goal(managerID: "", title: trimmed); made.id = requestID; made.detail = detail; made.projectIDs = projectIDs
        made.spunOffFrom = goal.spunOffFrom
        return made
    }
    public var canCreateSideGoal: Bool { hello?.supports(.goalSideGoals) == true }
    /// Whether the host takes New goal's "You go first" (feature `goal.create.workState`, #282),
    /// as its last hello said.
    public var canStartGoalWithUserAction: Bool { hello?.supports(.goalCreateWorkState) == true }
    @discardableResult public func createGoal(from draft: NewGoalDraft) throws -> Goal {
        guard draft.canCreate, newGoalDraftOwner == nil || newGoalDraft() == draft else { throw YmuxError.message("Review the current goal draft before creating it") }
        if let blocker = newGoalCreationBlocker(draft) { throw YmuxError.message(blocker) }
        guard !pendingGoalDrafts.values.contains(where: { $0.id == draft.id }) else { throw YmuxError.message("This goal is already waiting for the host") }
        let projects = ([draft.project] + draft.additional.sorted()).filter { !$0.isEmpty }
        guard projects.allSatisfy({ id in view.projects.contains { $0.id == id } }) else { throw YmuxError.message("Choose a project on this host") }
        let choice = view.availableModelChoices.first { $0.id == draft.modelSelection }
        guard draft.modelSelection.isEmpty || choice != nil else { throw YmuxError.message("Choose an available model") }
        return try createGoal(title: draft.title, detail: draft.detail, projectIDs: projects, workState: GoalWorkState(rawValue: draft.workState) ?? .agent, humanAction: draft.humanAction, modelChoice: choice, newProject: draft.newProject == true && projects.isEmpty, consumingDraft: draft, id: nil)
    }
    public func assignManager(_ id: String, parentID: String, expectedRevision: Int) throws { throw Self.unavailable("Changing a goal's lead") }
    /// The sidebar order is this Mac's (#278): the app moves a remote goal with this Mac's
    /// coordinator, by its `SidebarOrder` key, and never asks the host.
    public func moveGoal(_ id: String, direction: Int, among visibleIDs: [String]) throws { throw Self.unavailable("Reordering goals") }
    public func pinSession(_ sessionID: String?, forGoal goalID: String) throws { throw Self.unavailable("Pinning an agent") }
    public func requestGoalReview(_ id: String) throws { throw Self.unavailable("Asking for a review") }
    public func delegateGoal(_ id: String, expectedRevision: Int, caller: String, modelChoice: ModelChoice?) async throws -> String { throw Self.unavailable("Delegating a goal") }
    public func restartGoalLead(_ goalID: String) async throws { throw Self.unavailable("Restarting a lead agent") }
    public func deleteGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int) throws { throw Self.unavailable("Editing artifacts") }
    public func editGoalArtifact(_ goalID: String, artifactID: String, title: String, link: String, detail: String, expectedRevision: Int) throws { throw Self.unavailable("Editing artifacts") }
    public func setGoalArtifactsFinished(_ goalID: String, artifactIDs: [String], finished: Bool, expectedRevision: Int, now: Date) throws { throw Self.unavailable("Editing artifacts") }
    public func renameGoal(_ id: String, title: String, expectedRevision: Int) throws { throw Self.unavailable("Renaming a goal") }
    public func setGoalProjects(_ id: String, projectIDs: [String], expectedRevision: Int) throws { throw Self.unavailable("Changing a goal's projects") }
    public func setGoalParent(_ id: String, parentID: String?, expectedRevision: Int, caller: String) throws { throw Self.unavailable("Nesting goals") }
    public func setGoalRoutingInstructions(_ text: String) throws { throw Self.unavailable("Routing instructions") }
    @discardableResult public func placeGoal(_ id: String, relativeTo targetID: String, after: Bool, among visibleIDs: [String]) throws -> Bool { throw Self.unavailable("Reordering goals") }
    public func newManagerConversation() throws -> String { throw Self.unavailable("The goal manager") }
    public func closeManagerConversation(_ id: String) async throws -> String { throw Self.unavailable("The goal manager") }
    public func useManagerConversation(_ id: String) {}
    public func renameManagerConversation(_ id: String, name: String) throws { throw Self.unavailable("The goal manager") }
    public func clearGoalManager(requestID: String?, conversationID: String?) async throws -> Bool { throw Self.unavailable("The goal manager") }
    public func goalManagerClearBlocker(conversationID: String?) -> String? { goalManagerClearBlocker() }
    public func markManagerDiscussionSeen(conversationID: String?) {}
    public func messageGoalManager(_ text: String, conversationID: String?) async throws -> String { throw Self.unavailable("The goal manager") }
    public func messageGoalManager(_ text: String) async throws -> String { throw Self.unavailable("The goal manager") }
    public func clearGoalManager(requestID: String?) async throws -> Bool { throw Self.unavailable("The goal manager") }
    public func goalManagerClearBlocker() -> String? { "The goal manager of another Mac can't be cleared from here." }
    public func markManagerDiscussionSeen() {}
    private func requireQuickChat() throws {
        guard hello?.supports(.quickChat) == true else { throw Self.unavailable("Quick chat") }
        guard link == .connected else { throw YmuxError.message("\(config.name) is offline") }
    }
    public func newQuickChatConversation(projectID: String? = nil) async throws -> String {
        try requireQuickChat()
        let id = try await client.mutateQuickChat(projectID: projectID)
        try await waitForChat { $0.quickChat(id) != nil }
        return id
    }
    public func renameQuickChatConversation(_ id: String, name: String) async throws {
        try requireQuickChat()
        try await client.editQuickChat(.init(id, action: .rename, name: name))
    }
    @discardableResult public func closeQuickChatConversation(_ id: String) async throws -> String {
        try requireQuickChat()
        return try await client.mutateQuickChat(close: id)
    }
    @discardableResult public func messageQuickChat(_ text: String, conversationID: String?, entryID: String?) async throws -> String {
        try requireQuickChat()
        let id: String
        if let conversationID { id = conversationID } else { id = try await quickChatSession() }
        let upload = try replyAttachments(id, text: text, quick: true)
        let message = HostAPI.ManagerMessage(text: upload.text, requestID: entryID ?? UUID().uuidString, attachments: upload.attachments, conversationID: id)
        return try await client.sendQuickChat(message).outcome
    }
    @discardableResult public func clearQuickChat(conversationID: String?, requestID: String?) async throws -> Bool {
        try requireQuickChat()
        guard let id = view.quickChat(conversationID)?.id else { throw YmuxError.message("That quick chat is closed.") }
        return try await !client.clearQuickChat(.init(requestID: requestID ?? UUID().uuidString, conversationID: id)).duplicate
    }
    public func quickChatClearBlocker(conversationID: String?) -> String? {
        view.clearBlocker(.quickChat, busy: false, conversationID: conversationID)
    }
    public func setQuickChatModel(_ choice: ModelChoice, conversationID: String?) async throws {
        try requireQuickChat()
        guard let id = view.quickChat(conversationID)?.id else { throw YmuxError.message("Choose a project first.") }
        try await client.editQuickChat(.init(id, action: .model, model: HostWorkspaceMapping.ref(choice)))
    }
    public func markQuickChatDiscussionSeen(conversationID: String?) {
        guard let chat = view.quickChat(conversationID), view.discussionForQuickChat(chat.id)?.unseenAt != nil else { return }
        Task { try? await client.editQuickChat(.init(chat.id, action: .seen)) }
    }
    public func setProjectIcon(_ id: String, iconID: String?) throws { throw Self.unavailable("Project icons") }
    @discardableResult public func createHomeProject() throws -> Project { throw Self.unavailable("Creating projects") }

    // Discussion.
    /// Queued with a request ID. If the host refuses the reply, its text goes into the goal's draft.
    public func postGoalLedgerReply(_ id: String, text: String, action: String?, clearDraft: Bool) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw YmuxError.message("Write a reply first") }
        guard let goal = view.state.goals?.first(where: { $0.id == id }) else { throw YmuxError.message("No such goal on \(config.name)") }
        guard pendingGoals[id] == nil else { throw YmuxError.message("This goal hasn't reached \(config.name) yet") }
        let requestID = UUID().uuidString
        let (sent, attachments) = try replyAttachments(id, text: text)
        pendingReplies[requestID] = PendingReply(goalID: id, text: text, action: action)
        if let action, goal.humanActions.contains(action) {
            enqueue(.replyToAction(HostAPI.ActionReply(goalID: id, action: action, text: sent, requestID: requestID, attachments: attachments)))
        } else {
            enqueue(.reply(HostAPI.Reply(goalID: id, text: sent, requestID: requestID, attachments: attachments)))
        }
        if clearDraft { ledgerDrafts[id] = GoalLedgerDraft() }
        scheduleSave()
    }
    /// A tap on a request's fixed answer (#400): queued as a reply to the request, like the reply
    /// box's, but the goal's draft stays. If the host refuses it, nothing goes into the draft.
    public func answerHumanAction(_ goalID: String, action: String, text: String, requestID: String) throws {
        guard view.state.goals?.contains(where: { $0.id == goalID }) == true else { throw YmuxError.message("No such goal on \(config.name)") }
        guard pendingGoals[goalID] == nil else { throw YmuxError.message("This goal hasn't reached \(config.name) yet") }
        guard !queue.contains(where: { command in
            guard case .replyToAction(let reply) = command else { return false }
            return reply.goalID == goalID && reply.action == action
        }) else { throw YmuxError.message("A reply to this request is already on its way") }
        enqueue(.replyToAction(HostAPI.ActionReply(goalID: goalID, action: action, text: text, requestID: requestID)))
    }
    public func completeHumanAction(_ goalID: String, action: String, now: Date, requestID: String?) throws {
        enqueue(.completeAction(HostAPI.ActionCompletion(goalID: goalID, action: action, requestID: requestID ?? UUID().uuidString)))
    }
    public func editGoalLedgerComment(_ goalID: String, entryID: String, text: String, expectedRevision: Int, now: Date) throws { throw Self.unavailable("Editing a discussion entry") }
    public func editHumanAction(_ goalID: String, action: String, to newAction: String, now: Date) throws { throw Self.unavailable("Editing a request") }
    public func deleteGoalLedgerComment(_ goalID: String, entryID: String, expectedRevision: Int, now: Date) throws { throw Self.unavailable("Deleting a discussion entry") }

    // Agents.
    public func answer(_ request: Attention, response: Object) async throws {
        let id = UUID().uuidString
        // Its card says what became of it, so this waits for the host, also while the connection is down.
        let result = try await withCheckedThrowingContinuation { answering[id] = $0; enqueue(.answer(HostAPI.AttentionAnswer(attentionID: request.id, response: HostAPI.JSONValue(any: response), requestID: id))) }
        // An approval that's over is no loss, but this answer was the user's own words to the agent.
        if result.outcome == "gone", request.method == Attention.codexAsked, string(response["decision"]).isEmpty { throw YmuxError.message("This question is no longer open, so your answer wasn’t sent") }
    }
    public func archiveSettledSession(_ id: String) throws { throw Self.unavailable("Archiving an agent") }
    public func interrupt(_ id: String) async throws {
        guard hello?.supports(.agyACP) == true else { throw Self.unavailable("Interrupting an agent") }
        _ = try await client.interruptSession(id)
    }
    public func interruptBlockingTurn(_ threadID: String) async throws { throw Self.unavailable("Interrupting an agent") }
    @discardableResult public func refresh(_ id: String) async throws -> Object { throw Self.unavailable("Refreshing an agent") }
    public func send(_ id: String, text: String, caller: String, expectedRevision: Int?, title: String?) async throws { throw Self.unavailable("Messaging an agent directly") }
    @discardableResult public func promptSession(_ id: String, text: String, steers: Bool) async throws -> HostAPI.SessionPromptOutcome {
        guard hello?.supports(.sessionPrompt) == true else { throw Self.unavailable("Messaging an agent directly") }
        guard let session = view.session(id), let goalID = view.goalID(of: session) else { throw Self.unavailable("Messaging an agent directly") }
        let res = try await client.promptSession(goalID: goalID, sessionID: id, text: text, requestID: UUID().uuidString)
        return HostAPI.SessionPromptOutcome(rawValue: res.outcome) ?? .started
    }
    /// A change that comes while the whole feed is on its way waits for it.
    private func feedChanged(_ change: HostAPI.SessionFeedSnapshot) {
        let id = change.sessionID
        if inFlightFeedLoads[id] != nil, change.base != nil { heldFeedChanges[id, default: []].append(change); return }
        if !liveOutput.applyRemoteFeed(change, epoch: feedEpoch) { Task { await loadSessionFeed(id) } }
    }
    public func inspectSession(_ request: SessionInspectRequest) async throws -> SessionInspection {
        guard hello?.supports(.sessionInspect) == true else {
            throw YmuxError.message("Update ymux on \(config.name) to see session details.")
        }
        return try await client.inspectSession(request)
    }
    public var supportsFeedReload: Bool { link == .connected && hello?.supports(.sessionFeedReload) == true }
    public func reloadSessionFeed(_ id: String) async {
        guard supportsFeedReload else { return }
        // An ordinary in-flight snapshot must not swallow the explicit refresh.
        await inFlightFeedLoads[id]?.value
        await fetchSessionFeed(id, reload: true)
    }
    public func loadSessionFeed(_ id: String) async { await fetchSessionFeed(id, reload: false) }
    private func fetchSessionFeed(_ id: String, reload: Bool) async {
        guard link == .connected, hello?.supports(.agyACP) == true else { return }
        if let existing = inFlightFeedLoads[id] {
            await existing.value
            return
        }
        let requestEpoch = feedEpoch
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightFeedLoads.removeValue(forKey: id) }
            let answer = try? await self.client.sessionFeed(id, reload: reload)
            let held = self.heldFeedChanges.removeValue(forKey: id) ?? []
            guard let snapshot = answer, self.feedEpoch == requestEpoch else { return }
            self.liveOutput.applyRemoteFeed(snapshot, epoch: requestEpoch)
            for change in held { self.liveOutput.applyRemoteFeed(change, epoch: requestEpoch) }
        }
        inFlightFeedLoads[id] = task
        await task.value
    }
    public func setHeadless(_ id: String, _ headless: Bool) async throws {
        guard hello?.supports(.sessionPanel) == true else { throw Self.unavailable("Chat UI") }
        _ = try await client.setSessionPanel(id, headless)
        // What it held before isn't in the order of what comes next.
        liveOutput.clearFeed(for: id)
        if headless { await loadSessionFeed(id) }
    }
    /// What this Mac can tell; the host checks the rest.
    public func headlessBlocker(_ id: String) -> String? {
        guard link == .connected else { return "\(config.name) isn't connected." }
        guard hello?.supports(.sessionPanel) == true else { return "Update ymux on \(config.name) to use Chat UI for this agent." }
        guard let s = view.session(id), s.provider.canUsePanel, !s.archived, !s.isHistoryOnly else { return "Choose an active Claude Code, Codex or Pi agent." }
        if s.provider == .codex { return nil }
        return s.activeTurn != nil ? "It's working; wait for it to finish." : view.isHeldUp(id) ? "Answer its open request first." : nil
    }
    public func openInNativeTUI(_ id: String) async throws { throw Self.unavailable("Opening Antigravity TUI") }
    public func wake(_ id: String, for reason: WakeReason) async throws { throw Self.unavailable("Resuming an agent") }
    public func startNewLead(insteadOf id: String) throws { throw Self.unavailable("Replacing a lead") }
    public func hibernateNow(_ id: String) async throws { throw Self.unavailable("Hibernating an agent") }
    public func hibernationBlockers(_ id: String, manual: Bool, now: Date) -> [HibernationBlocker] { [HibernationBlocker(.otherHost, "This host doesn't hibernate agents.")] }
    public func steer(_ id: String, text: String) async throws { throw Self.unavailable("Messaging an agent directly") }
    public func canArchiveSettledSession(_ s: Session) -> Bool { false }
    public func changeModel(_ id: String, to choice: ModelChoice) async throws { throw Self.unavailable("Changing an agent's model") }
    public func createStandaloneSession(projectID: String, readOnly: Bool, modelChoice: ModelChoice?) async throws -> String { throw Self.unavailable("Starting an agent") }
    public func createSession(projectID: String, title: String, workspace: String, manager: Bool, readOnly: Bool, parentID: String?, select: Bool, coordinatorGoalID: String?, coordinatorGeneration: Int?, standalone: Bool, modelChoice: ModelChoice?, quickChat: Bool, sideChatGoalID: String?) async throws -> String { throw Self.unavailable("Starting an agent") }
    public func postSideChatDraft(_ sessionID: String, text: String, now: Date) throws { throw Self.unavailable("Side chats") }
    public func acknowledge(_ id: String) {}
    public func setProjectArchived(_ id: String, archived: Bool) throws { throw Self.unavailable("Archiving projects") }
    public func connect() async throws { reconnectNow() }
    public func refreshModelCatalog() async { try? await refreshModelCapabilitiesAfterUpdate() }
    public func refreshModelCapabilitiesAfterUpdate() async throws {
        let deadline = Date().addingTimeInterval(40)
        while link != .connected, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        guard link == .connected else { throw Self.unavailable("Refreshing models while the host is offline") }
        guard hello?.supports(.modelsRefresh) == true else { throw Self.unavailable("Refreshing models requires the updated ymuxd to be running") }
        try await client.refreshModelCapabilities()
    }
    public func discoverProjectsAsync() async {}
    public func idleMailHold(_ id: String, now: Date) -> String? { nil }

    // Review: RemoteHostReview.swift.

    // Schedules.
    public func pollPullRequestWatchNow(goalID: String, checkID: String) {}
    // Triggers, through the host API.
    public var triggerListing: HostAPI.Triggers? { tracking.access(.host); return remoteTriggers }
    public var pendingTriggerCount: Int { tracking.access(.host); return remoteTriggers?.pendingCount ?? 0 }
    public func refreshTriggers() async throws {
        guard await client.supports(.triggers) else { remoteTriggers = nil; return }
        let list = try await client.triggers()
        if list != remoteTriggers { changes.send(); remoteTriggers = list }
    }
    public func decideTrigger(id: String, version: String, decision: String, reason: String?) async throws {
        _ = try await client.decideTrigger(id: id, version: version, decision: decision, reason: reason)
        try? await refreshTriggers()
    }
    public func runTriggerOnce(_ run: HostAPI.TriggerRunOnce) async throws -> HostAPI.TriggerRunResult { try await client.runTriggerOnce(run) }
    @discardableResult public func saveScheduledGoal(_ schedule: ScheduledGoal, expectedRevision: Int?, now: Date) throws -> ScheduledGoal { throw Self.unavailable("Scheduled goals") }
    public func deleteScheduledGoal(_ id: String, expectedRevision: Int) throws { throw Self.unavailable("Scheduled goals") }
    @discardableResult public func runScheduledGoalNow(_ id: String, now: Date) throws -> Goal { throw Self.unavailable("Scheduled goals") }

    // The Mac app's shared New goal draft; reply drafts remain in this host's cache.
    public func newGoalDraft() -> NewGoalDraft { tracking.access(.host); return newGoalDraftOwner?.newGoalDraft() ?? newDraft }
    public func stageNewGoalDraft(_ draft: NewGoalDraft) { if let owner = newGoalDraftOwner { owner.stageNewGoalDraft(draft) } else { newDraft = draft; scheduleSave() } }
    public func discardNewGoalDraft() throws { if let owner = newGoalDraftOwner { try owner.discardNewGoalDraft() } else { newDraft = NewGoalDraft(); scheduleSave(); changes.send() } }
    public func goalLedgerDraft(_ id: String) -> GoalLedgerDraft { tracking.access(.host); return ledgerDrafts[id] ?? GoalLedgerDraft() }
    public func stageGoalLedgerDraft(_ id: String, draft: GoalLedgerDraft) { ledgerDrafts[id] = draft; scheduleSave() }
    public func saveGoalLedgerDraft(_ id: String, draft: GoalLedgerDraft) throws { ledgerDrafts[id] = draft; scheduleSave() }
    public func flushGoalLedgerDrafts() throws { try newGoalDraftOwner?.flushGoalLedgerDrafts(); scheduleSave() }
    public func discardSideChatDraft(_ sessionID: String) {}

    // Chats.
    public func quickChatSession() async throws -> String {
        if let id = view.quickChat?.id { return id }
        return try await newQuickChatConversation()
    }
    public func sideChatSession(_ goalID: String, fresh: Bool) async throws -> String { throw Self.unavailable("Side chats") }

    // Local files: none on this Mac.
    public func savedHistoryDirectory(_ id: String) throws -> URL { throw Self.unavailable("Saved history") }
    /// In the mirror folder (RemoteHostFiles.swift); only its folder matters, for images.
    public func goalLedgerURL(_ id: String) -> URL? { filesDirectory?.appendingPathComponent("\(id).md") }
    public func exportGoalLedgers(changedOnly: Bool) {}
    /// Pasted images wait here until their reply is sent as `attachments`.
    public func goalLedgerAttachmentDirectory(_ id: String) throws -> URL {
        // Like the local one, the folder `assets/<goal>/…` links are relative to.
        guard let directory = filesDirectory else { throw Self.unavailable("Attachments") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    public func ensureGoalLedger(_ id: String) throws {}
    public func newGoalDraftDirectory(_ draft: NewGoalDraft) -> URL { newGoalDraftOwner?.newGoalDraftDirectory(draft) ?? FileManager.default.temporaryDirectory.appendingPathComponent("ymux-remote-draft-\(draft.id)") }
    public func discussionAttachmentDirectory(_ kind: SessionDiscussionKind) -> URL? { kind == .quickChat ? filesDirectory?.appendingPathComponent("quick-chat") : nil }

    // Preferences: the client's, saved with the local host.
    public func saveUI() {}
}

extension RemoteHost {
    /// Runs the connect command in a login shell (so `coder` or `ssh` from Homebrew is on
    /// PATH in an app started from Finder), its stdin and stdout the connection.
    nonisolated public static func processConnector(shell: String = defaultShell) -> @Sendable (String) throws -> RemoteLink {
        { command in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-lc", command]
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.standardInput = input; process.standardOutput = output; process.standardError = errors
            let tail = ErrorTail()
            errors.fileHandleForReading.readabilityHandler = tail.reader
            try process.run()
            let connection = StreamHostConnection(input: output.fileHandleForReading.fileDescriptor, output: input.fileHandleForWriting.fileDescriptor, ownsDescriptors: false)
            let pipes = [input, output, errors]
            return RemoteLink(connection: connection, stop: {
                connection.close()
                if process.isRunning { process.terminate() }
                errors.fileHandleForReading.readabilityHandler = nil
                _ = pipes  // keeps the pipes open as long as the link
                try? input.fileHandleForWriting.close()
            }, diagnostics: { tail.text })
        }
    }
    nonisolated public static var defaultShell: String {
        #if os(macOS)
        "/bin/zsh"
        #else
        "/bin/sh"
        #endif
    }
}

/// The last few kilobytes a command wrote to stderr.
final class ErrorTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.withLock { data.append(chunk); if data.count > 8192 { data = data.suffix(4096) } } }
    /// A `readabilityHandler` that keeps the tail. At end of file `availableData` is empty and
    /// the handler would be called again at once, forever, spinning a core: it removes itself (#481).
    var reader: @Sendable (FileHandle) -> Void {
        { [self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { append(chunk) }
        }
    }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
