import Foundation
import Combine
import Observation
import YmuxCore
import YmuxMac

/// The remote hosts this Mac shows beside its own goals (remote plan, step 6b), from
/// Settings → Remote Hosts (`Settings.remoteHosts`, host-local). Each is a `RemoteHost`
/// with its own connection, cache file (`<data>/remote-hosts/<id>.json`), client state and
/// redraw schedule, which follows typing as the local one does (#121). Only `hosts`
/// is published, and it changes only with the configuration: a view that shows a host's
/// data observes that host, so a streaming remote host never redraws the whole window.
@MainActor final class RemoteHosts: ObservableObject {
    static let shared = RemoteHosts()
    @Published private(set) var hosts: [RemoteHost] = [] { didSet { updateCounts() } }
    private weak var local: Coordinator?
    /// The sidebar's Inbox and Scheduled goals counts, over this Mac and every host.
    let counts = SidebarCounts()
    private var connector: @Sendable (String) throws -> RemoteLink = RemoteHost.processConnector()
    /// Called for each host as it's added (notifications register here).
    var onAdd: ((RemoteHost) -> Void)?
    /// Sends Settings → Models to the hosts when they change (#273).
    private var modelSync: AnyCancellable?
    private var freshLeadSync: AnyCancellable?
    /// Gives the hosts' views this Mac's appearance settings when they change (#305).
    private var appearanceSync: AnyCancellable?
    /// Rebuilds the hosts' projections when this Mac's groups change (#373).
    private var groupSync: AnyCancellable?
    /// Moves goals between this Mac and the hosts (#307); it resumes unfinished moves when a host connects.
    private(set) var mover: GoalMover?
    /// Remote goals' requests for local tasks this Mac runs (#313).
    private(set) var localTasks: LocalTaskRunner?
    private var moveResumes: [String: AnyCancellable] = [:]

    /// Starts the configured hosts. `connector` replaces the connect command's process (tests, the perf probe).
    func start(local: Coordinator, connector: (@Sendable (String) throws -> RemoteLink)? = nil) {
        self.local = local
        if let connector { self.connector = connector }
        local.projection.addRebuildHandler { [weak self] in self?.updateCounts() }
        // This Mac keeps the sidebar order of every host's goals (#278).
        local.remoteSidebarGoals = { [weak self] in
            self?.hosts.map { host in
                // Stars, once the host's data is here, become the Starred group (#373).
                SidebarOrder.Remote(hostID: host.config.id, goalIDs: host.view.orderedGoals.map(\.id),
                                    starredIDs: host.hasWorkspace ? (host.view.state.goals ?? []).filter { $0.starred == true }.map(\.id) : nil,
                                    sideGoals: Dictionary((host.view.state.goals ?? []).compactMap { goal in goal.spunOffFrom.map { (goal.id, $0) } }, uniquingKeysWith: { a, _ in a }))
            } ?? []
        }
        // The goal manager lists them and creates goals on them (#282).
        local.remoteHosts = { [weak self] in self?.hosts ?? [] }
        mover = GoalMover(local: local, localName: Host.current().localizedName ?? "This Mac") { [weak self] in self?.hosts ?? [] }
        localTasks = LocalTaskRunner(local: local, localName: Host.current().localizedName ?? "This Mac") { [weak self] in self?.hosts ?? [] }
        apply(local.state.settings.remoteHosts ?? [])
        // Starred became a group (#373): this Mac's stars now, each host's once its data is here.
        local.migrateStarredGoalsToGroups()
        // A remote host's goals in this Mac's groups leave its status sections (#373).
        groupSync = local.$state.map(\.goalGroups).removeDuplicates().dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.hosts.forEach { $0.projection.setNeedsRebuild() } } }
        // A result the local goal produced while the app was closed, or a claim that didn't finish, goes on now.
        localTasks?.resumeAll()
        // Remote hosts follow this Mac's Settings → Models (#273). Each host also sends them when it connects.
        modelSync = local.$state.map(\.settings).removeDuplicates { $0.modelsForRemoteHosts == $1.modelsForRemoteHosts && $0.remotePiModels == $1.remotePiModels && $0.remoteAgyModels == $1.remoteAgyModels }
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] settings in self?.hosts.forEach { $0.syncModelSettings(settings.modelsForRemoteHost($0.config.id)) } }
        freshLeadSync = local.$state.map(\.settings.newBackgroundGoalThreshold).removeDuplicates().dropFirst()
            .sink { [weak self] threshold in
                for host in self?.hosts ?? [] where host.link == .connected {
                    Task { await host.syncFreshLeadDefault(threshold) }
                }
            }
        // A remote goal's pages follow this Mac's theme and text sizes at once, as local ones do
        // (#305): its view carries them, and otherwise kept the old ones until the host changed.
        appearanceSync = local.$state.map(\.settings).removeDuplicates { $0.clientAppearance == $1.clientAppearance }
            .sink { [weak self] settings in self?.hosts.forEach { $0.localSettingsChanged(settings) } }
        updateCounts()
    }

    private func updateCounts() {
        guard let local else { return }
        counts.update(local: local, hosts: hosts)
    }

    var cacheDirectory: URL? { local?.directory.appendingPathComponent("remote-hosts") }
    /// This Mac's vaults, where a remote host's projects and notes open in Obsidian (#276).
    var obsidianVaults: LocalObsidianVaults { LocalObsidianVaults(projectRoot: local?.state.settings.projectRoot ?? "", registered: GoalArtifact.obsidianVaults()) }

    /// This Mac's coordinator, which keeps the sidebar order of every host's goals (#278).
    var localModel: Coordinator? { local }
    /// A host's goals take their place in this Mac's order (`SidebarOrder`, #278): new ones
    /// at the bottom, and one that starts needing you at the bottom too, as local ones do.
    private func order(_ host: RemoteHost) {
        // After this turn, when `hosts` has the host (its first build reports from `start`).
        host.onGoalsAdded = { [weak self] in DispatchQueue.main.async { self?.local?.recordSidebarOrder(); self?.local?.migrateStarredGoalsToGroups() } }
        // Which of its goals are in this Mac's groups (#373).
        let hostID = host.config.id
        host.projection.groupedIDs = { [weak self] in self?.local?.groupedGoalIDs(host: hostID) ?? [] }
        host.projection.addRebuildHandler { [weak self] in self?.updateCounts() }
        host.onEnteredNeedsYou = { [weak self] keys in self?.local?.sendToBottom(keys) }
        // A trusted goal's new request starts here before its line notifies (#362).
        localTasks?.watch(host)
    }
    /// The merged sidebar's hosts: this Mac, then the remote hosts in Settings order.
    func sidebarHosts(local: WorkspaceProjection) -> [MergedSidebar.Host] {
        [MergedSidebar.Host(local, id: nil)] + hosts.map { MergedSidebar.Host($0.projection, id: $0.config.id) }
    }

    /// Brings the running hosts in line with the configuration: new ones start, removed
    /// ones stop and forget their cache, and a changed command reconnects.
    func apply(_ configs: [RemoteHostConfig]) {
        guard let local else { return }
        var next: [RemoteHost] = []
        for config in configs {
            if let existing = hosts.first(where: { $0.config.id == config.id }) {
                if existing.config.name == config.name, existing.config.command == config.command {
                    existing.updateVSCodeRemote(config.vsCodeRemote)
                    next.append(existing)
                    continue
                }
                existing.stop()
            }
            let host = RemoteHost(config: config, cacheDirectory: cacheDirectory, baseSettings: { [weak local] in local?.state.settings ?? Settings() }, connector: connector)
            do { try host.shareNewGoalDraft(with: local) } catch { local.ui.errorMessage = "Could not recover the saved draft from \(config.name): \(error.localizedDescription)" }
            host.onCommandFailed = { [weak host] message in host?.ui.errorMessage = message }
            host.onReplyDraftRestored = { id in NotificationCenter.default.post(name: .composerReload, object: id) }
            order(host)
            // A remote host's swaps and redraws wait for pauses in typing too, by the app's own keys.
            host.viewRefresh.keySource = local.viewRefresh
            host.start()
            onAdd?(host)
            next.append(host)
            // An unfinished move with this host goes on once it's connected (#307).
            moveResumes[config.id] = host.status.$value.map { $0.link == .connected }.removeDuplicates().filter { $0 }
                .sink { [weak self] _ in DispatchQueue.main.async { self?.mover?.resumeAll(); self?.localTasks?.resumeAll() } }
        }
        for gone in hosts where !configs.contains(where: { $0.id == gone.config.id }) {
            gone.forget()
        }
        hosts = next
        // Trust in a host's goals ends with its Settings entry (#362).
        localTasks?.pruneTrust(keepingHosts: Set(configs.map(\.id)))
    }

    /// A host that isn't in Settings, with its own connector (the perf probe's).
    func attach(_ config: RemoteHostConfig, connector: @escaping @Sendable (String) throws -> RemoteLink) -> RemoteHost {
        let host = RemoteHost(config: config, cacheDirectory: nil, baseSettings: { [weak local] in local?.state.settings ?? Settings() }, connector: connector)
        if let local { do { try host.shareNewGoalDraft(with: local) } catch { local.ui.errorMessage = error.localizedDescription } }
        host.viewRefresh.keySource = local?.viewRefresh
        order(host)
        host.start()
        onAdd?(host)
        hosts.append(host)
        return host
    }

    /// Saves the configuration in this Mac's settings and applies it.
    func save(_ configs: [RemoteHostConfig]) throws {
        guard let local else { return }
        local.state.settings.remoteHosts = configs.isEmpty ? nil : configs
        try local.persist("settings.remoteHosts")
        apply(configs)
    }
    var configs: [RemoteHostConfig] { local?.state.settings.remoteHosts ?? [] }

    /// The remote host that has this goal (or the pending new goal), if one does.
    /// A copy that moved away or is still arriving (#307) counts only when no host has the goal itself;
    /// `live` asks for a host that has the goal itself.
    func host(forGoal id: String, live: Bool = false) -> RemoteHost? {
        let having = hosts.filter { $0.view.hasGoal(id) }
        let itself = having.first { $0.view.goal(id)?.move.map { $0.stage == .leaving } ?? true }
        return live ? itself : itself ?? having.first
    }
    func host(id: String) -> RemoteHost? { hosts.first { $0.config.id == id } }

    /// Writes every host's cache and closes its connection (at quit).
    func saveAll() async { for host in hosts { await host.save(); host.stop() } }

    // ⇧⌘J and ⌘P across hosts (step 6c; `HostNavigation`). They read each host's
    // current view when called, without observing remote hosts.
    private var navigationRemotes: [HostNavigation.Remote] {
        hosts.map { HostNavigation.Remote(hostID: $0.config.id, name: $0.config.name, view: $0.view) }
    }
    /// Everything waiting on the user, on this Mac and every remote host, oldest first.
    func needsYouItems(local: WorkspaceView) -> [NeedsYouItem] {
        hosts.isEmpty ? local.needsYouItems() : HostNavigation.needsYouItems(local: local, remotes: navigationRemotes)
    }
    /// Whether anything waits on the user on any host. The Go menu's ⇧⌘J items ask on every
    /// keystroke, so with no remote host this doesn't date or order the list (#432).
    func hasNeedsYouItems(local: WorkspaceView) -> Bool {
        hosts.isEmpty ? local.hasNeedsYouItems() : !needsYouItems(local: local).isEmpty
    }
    /// ⇧⌘J's stops: the sidebar's rows that need you on every host, in its order (#274).
    func needsYouStops(local: WorkspaceView, localProjection: WorkspaceProjection) -> [NeedsYouStop] {
        HostNavigation.needsYouStops(local: local, remotes: navigationRemotes, rows: needsYouRows(local: localProjection))
    }
    /// Every host's rows that need you, as the merged sidebar lists them (#274).
    func needsYouRows(local: WorkspaceProjection) -> [String] {
        hosts.isEmpty ? local.needsYouRows : MergedSidebar.needsYouRows(sidebarHosts(local: local))
    }
    /// The same, from this Mac's own projection, for a page that shows a remote goal.
    func needsYouRows(fallback: WorkspaceProjection) -> [String] { needsYouRows(local: local?.projection ?? fallback) }
    /// ⌘P's targets: this Mac's, then each remote host's goals and agents.
    func switcherTargets(local: WorkspaceView, recent: [String], current: String?) -> [NavigationTarget] {
        hosts.isEmpty ? local.switcherTargets(recent: recent, current: current)
            : HostNavigation.switcherTargets(local: local, remotes: navigationRemotes, recent: recent, current: current)
    }
}

extension RemoteHost {
    var offlineReason: String? { if case .offline(let reason) = link { return reason }; return nil }
    var isConnected: Bool { link == .connected }
}

/// The sidebar's Inbox and Scheduled goals counts over this Mac and its remote hosts. Each
/// host's projection keeps its own numbers; they're added up after any of them rebuilds and
/// published only when a total changes, so the two rows redraw when their number does
/// instead of listing every host's Inbox items at every change.
@Observable @MainActor final class SidebarCounts {
    /// Inbox mode's items that don't wait for their lead (`RemoteHosts.inboxItems`).
    private(set) var inbox = 0
    /// Triggers waiting for the user's approval.
    private(set) var scheduled = 0

    func update(local: Coordinator, hosts: [RemoteHost]) {
        let owned = hosts.isEmpty ? [:] : HostNavigation.ownedGoalIDs(local: local.view, remotes: hosts.map { HostNavigation.Remote(hostID: $0.config.id, name: $0.config.name, view: $0.view) })
        let inbox = InboxQueue.count(local: local.projection.inbox, remotes: hosts.map { (hostID: $0.config.id, tally: $0.projection.inbox) }, owned: owned)
        let scheduled = local.projection.pendingTriggerCount + hosts.map(\.projection.pendingTriggerCount).reduce(0, +)
        if inbox != self.inbox { self.inbox = inbox }
        if scheduled != self.scheduled { self.scheduled = scheduled }
    }
}
