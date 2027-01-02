import Foundation
import Network
import Observation
import UIKit
import YmuxPairing
import YmuxProtocol

/// The app's state: the pairing, the host client's cache (shown even offline), and
/// the commands waiting to send. The client does the protocol work (docs/host-api.md);
/// this mirrors its state for SwiftUI, saves it, and connects while the app is active.
@MainActor @Observable final class AppModel {
    enum Connection: Equatable { case unpaired, connecting, connected, offline(String?) }

    private(set) var pairing: HostPairing?
    private(set) var connection: Connection = .unpaired
    private(set) var goals: [HostAPI.GoalSummary] = []
    /// The goals as agent text mentions them (#478); changes only with a title or a status.
    private(set) var goalMentions = GoalMentionIndex()
    /// A goal link opened from outside the app: the Goals tab shows the goal.
    var goalRequest: String?
    private(set) var quickChatRequest: UUID?
    private(set) var quickChats: [HostAPI.ManagerState] = []
    private(set) var quickChatThread: HostClient.ManagerThread?
    var quickChat: HostAPI.ManagerState? { quickChats.first { $0.sessionID == quickChatThread?.sessionID } }
    private(set) var managerRequest: UUID?

    func openManager(_ id: String) async throws {
        if quickChats.contains(where: { $0.sessionID == id }) {
            try await changeConversation(.open(id), quick: true)
            guard quickChat?.sessionID == id else { throw HostAPI.Failure(.notFound, "That quick chat is closed.") }
            quickChatRequest = UUID()
            return
        }
        if manager?.sessionID != id { try await changeConversation(.open(id)) }
        guard manager?.sessionID == id else { throw HostAPI.Failure(.notFound, "That conversation is closed.") }
        managerRequest = UUID()
    }
    struct MessageRequest: Equatable {
        let goalID: String
        let entryID: String
        let id = UUID()
    }
    var messageRequest: MessageRequest?
    var goalLinkNotice: String?
    @ObservationIgnored private var goalLinkRequest: Task<Void, Never>?
    private struct ActionReplyTarget: Hashable {
        let goalID: String
        let action: String
    }
    private var startingChoiceReplies: Set<ActionReplyTarget> = []
    /// The Mac's sidebar groups in order (feature `goal.groups`, #373); nil from an older Mac.
    private(set) var groups: [HostAPI.GoalGroupInfo]?
    private(set) var usageLimits: HostAPI.UsageLimits?
    private(set) var details: [String: HostAPI.GoalDetail] = [:]
    private(set) var discussions: [String: HostClient.Discussion] = [:]
    private(set) var queue: [HostClient.Command] = []
    private(set) var inFlight: String?
    private(set) var outcomes: [String: HostClient.Outcome] = [:]
    private(set) var sent: [String: HostClient.Command] = [:]
    private(set) var updatedAt: Date?
    private(set) var hostName: String?
    private(set) var projects: [HostAPI.Project] = []
    private(set) var models: [HostAPI.Model] = []
    /// What the Mac supports beyond protocol 1.0 (`HostAPI.Feature`), as it last said.
    private(set) var features: Set<String> = []
    /// Whether the Mac has said hello at least once, so `features` is what it supports.
    private(set) var knowsFeatures = false
    /// The Mac's scheduled goals as last read (feature `scheduledGoals`); nil until read.
    private(set) var scheduledGoals: [HostAPI.ScheduledGoal]?
    /// The Mac's triggers as last read (feature `triggers`); nil until read.
    private(set) var triggers: HostAPI.Triggers?
    /// The trigger requests on the goals when the triggers were last read.
    @ObservationIgnored private var triggerMarks: [String]?
    /// A trigger link the user opened: the Scheduled tab shows that trigger's card.
    var triggerRequest: TriggerRequest?
    var reviewLinkNotice: String?
    @ObservationIgnored private var reviewLinkRequest: Task<Void, Never>?
    /// The Mac's goal manager and its discussion (feature `managerDiscussion`, #280).
    private(set) var managers: [HostAPI.ManagerState] = []
    private(set) var manager: HostAPI.ManagerState?
    var managerConversationID: String? { supports(.managerConversations) ? manager?.sessionID : nil }
    private(set) var managerThread: HostClient.ManagerThread?
    /// The ymux version the Mac runs, as it last said hello.
    private(set) var macVersion: String?
    /// A restart of the Mac's ymux asked from this phone (#289), until it's back or gave up.
    private(set) var restart: RestartProgress?
    @ObservationIgnored private var instanceID: String?
    @ObservationIgnored private var restartWatch: Task<Void, Never>?
    /// The latest Run Now of each schedule: schedule ID → request ID.
    private(set) var scheduleRuns: [String: String] = [:]
    /// The client's internal state, shown when YMUX_DEBUG_STATE=1 (UI tests).
    private(set) var diagnostics = ""
    @ObservationIgnored let showsDiagnostics = ProcessInfo.processInfo.environment["YMUX_DEBUG_STATE"] == "1"

    @ObservationIgnored private var client: HostClient
    /// Discussion images from the Mac, cached on disk (`AttachmentImages`).
    @ObservationIgnored let images = AttachmentImages()
    @ObservationIgnored private let store: CacheStore
    @ObservationIgnored private let keychain: PairingStore
    @ObservationIgnored private var active = false
    @ObservationIgnored private var connecting = false
    @ObservationIgnored private var retryDelay: TimeInterval = 2
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pulling = false
    @ObservationIgnored private var pullDirty = false
    @ObservationIgnored private var saveScheduled = false

    init(store: CacheStore = .standard, keychain: PairingStore = PairingStore()) {
        self.store = store; self.keychain = keychain
        let env = ProcessInfo.processInfo.environment
        if env["YMUX_RESET"] == "1" {
            // Pairing, cache and every remembered setting (tab, opened sections), so each UI test starts alike (#299).
            keychain.delete(); store.delete()
            if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
        }
        // UI tests pair from the launch environment instead of typing the link (#299).
        if let link = env["YMUX_PAIR"].flatMap(HostPairing.init(link:)) { _ = keychain.save(link) }
        let cache = store.load()
        client = cache.map { HostClient(restoring: $0.client) } ?? HostClient()
        sent = cache?.sent ?? [:]; hostName = cache?.hostName
        pairing = keychain.load()
        connection = pairing == nil ? .unpaired : .offline(nil)
        if let snapshot = cache?.client { apply(snapshot, connected: false, inFlight: nil) }
        watchClient()
    }

    private func watchClient() {
        let client = self.client
        Task { await client.setOnChange { [weak self] in Task { @MainActor in self?.schedulePull() } } }
    }

    // MARK: Mirroring

    /// Mirrors the client after it changes. A change that arrives while a pull is
    /// running starts another, so the last change is always shown.
    private func schedulePull() {
        pullDirty = true
        guard !pulling else { return }
        pulling = true
        Task { @MainActor in
            while pullDirty {
                pullDirty = false
                try? await Task.sleep(nanoseconds: 50_000_000)
                await pull()
            }
            pulling = false
        }
    }
    private func pull() async {
        let client = self.client
        let state = await client.state()
        guard client === self.client else { return }
        apply(state.snapshot, connected: state.connected, inFlight: state.inFlight)
        if showsDiagnostics { diagnostics = state.diagnostics + " app=\(connection) connecting=\(connecting) modelQueue=\(queue.count) snapQueue=\(state.snapshot.queue.count) ids=\(queue.map { $0.requestID.prefix(4) }) entries=\(discussions.values.map(\.entries.count))" }
        scheduleSave()
    }
    private func apply(_ s: HostClient.Snapshot, connected: Bool, inFlight: String?) {
        let sorted = s.goals.values.sorted { $0.order < $1.order }
        if sorted != goals { goals = sorted }
        // Also goals that finished too long ago for the list, once they've been opened.
        let mentions = GoalMentionIndex(sorted + s.details.values.map(\.summary).filter { s.goals[$0.id] == nil })
        if mentions != goalMentions { goalMentions = mentions }
        // A proposal adds a request linking its card and a decision removes it: read the triggers again.
        let marks = HostAPI.triggerRequests(sorted.flatMap(\.humanActions))
        if marks != triggerMarks, connected { triggerMarks = marks; Task { await loadTriggers() } }
        if s.usageLimits != usageLimits { usageLimits = s.usageLimits }
        if s.groups != groups { groups = s.groups }
        if s.details != details { details = s.details }
        if s.discussions != discussions { discussions = s.discussions }
        if s.queue != queue { queue = s.queue }
        if s.outcomes != outcomes { outcomes = s.outcomes }
        if self.inFlight != inFlight { self.inFlight = inFlight }
        updatedAt = s.updatedAt
        if let name = s.hello?.hostName { hostName = name }
        if let hello = s.hello, macVersion != hello.ymuxVersion { macVersion = hello.ymuxVersion }
        instanceID = s.hello?.instanceID
        updateRestart(connected: connected)
        if let hello = s.hello, Set(hello.features ?? []) != features { features = Set(hello.features ?? []) }
        if s.hello != nil, !knowsFeatures { knowsFeatures = true }
        if s.scheduledGoals != scheduledGoals { scheduledGoals = s.scheduledGoals }
        let conversations = s.managers ?? s.manager.map { [$0] } ?? []
        if quickChats != s.quickChats { quickChats = s.quickChats ?? [] }
        if quickChatThread != s.quickChatThread { quickChatThread = s.quickChatThread }
        if managers != conversations { managers = conversations }
        if s.manager != manager { manager = s.manager }
        if s.managerThread != managerThread { managerThread = s.managerThread }
        if !s.projects.isEmpty { projects = s.projects }
        if !s.models.isEmpty { models = s.models }
        if pairing != nil, !connecting { connection = connected ? .connected : (connection == .connected ? .offline(nil) : connection) }
        if connected { retryDelay = 2 }
        else if case .offline = connection, active, retry == nil, !connecting { scheduleRetry() }
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            saveScheduled = false
            await save(wait: false)
        }
    }
    private func save(wait: Bool) async {
        let snapshot = await client.snapshot()
        let recent = Dictionary(uniqueKeysWithValues: sent.filter { id, _ in snapshot.outcomes[id] != nil || snapshot.queue.contains { $0.requestID == id } }.map { ($0.key, $0.value) })
        store.save(AppCache(client: snapshot, sent: recent, hostName: hostName), wait: wait)
    }

    // MARK: Pairing

    func pair(_ new: HostPairing) {
        let previousHost = pairing?.hostID
        guard keychain.save(new) else { connection = .offline("Couldn't save the pairing in the Keychain"); return }
        pairing = new
        if previousHost != new.hostID {
            let old = client; Task { await old.disconnect() }
            client = HostClient(); watchClient(); images.clear()
            goals = []; goalMentions = GoalMentionIndex(); groups = nil; usageLimits = nil; details = [:]; discussions = [:]; queue = []; outcomes = [:]; sent = [:]; updatedAt = nil; hostName = new.name
            scheduledGoals = nil; scheduleRuns = [:]; features = []; knowsFeatures = false; managers = []; manager = nil; managerThread = nil; quickChats = []; quickChatThread = nil
            restart = nil; macVersion = nil; inlineAppWrites = [:]; triggers = nil; triggerMarks = nil
        }
        connection = .offline(nil)
        connect()
    }
    func unpair() {
        let old = client; Task { await old.disconnect() }
        keychain.delete(); store.delete(); images.clear()
        pairing = nil; client = HostClient(); watchClient()
        goals = []; goalMentions = GoalMentionIndex(); groups = nil; usageLimits = nil; details = [:]; discussions = [:]; queue = []; outcomes = [:]; sent = [:]; updatedAt = nil; hostName = nil
        scheduledGoals = nil; scheduleRuns = [:]; features = []; knowsFeatures = false; managers = []; manager = nil; managerThread = nil; quickChats = []; quickChatThread = nil
        restart = nil; macVersion = nil; restartWatch?.cancel(); inlineAppWrites = [:]; triggers = nil; triggerMarks = nil
        connection = .unpaired
    }

    // MARK: Connection

    func becameActive() {
        active = true
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied else { return }
                Task { @MainActor in self?.retryDelay = 2; self?.connect() }
            }
            monitor.start(queue: DispatchQueue(label: "ymux.path"))
            pathMonitor = monitor
        }
        connect()
    }
    func enteredBackground() {
        active = false
        retry?.cancel(); retry = nil
        pathMonitor?.cancel(); pathMonitor = nil
        let client = self.client
        Task {
            await save(wait: true)
            await client.disconnect()
        }
    }

    func connect() {
        guard active, let pairing, !connecting else { return }
        let client = self.client
        connecting = true; connection = .connecting
        retry?.cancel(); retry = nil
        Task {
            if await client.connected { connecting = false; connection = .connected; return }
            do {
                let socket = try await WebSocketHostConnection.open(pairing, device: UIDevice.current.name)
                try await client.connect(socket, client: "ymux iOS")
                connecting = false; connection = .connected; retryDelay = 2
                try? await client.loadChoices()
            } catch WebSocketHostConnection.Failure.denied {
                connecting = false; connection = .offline("Your Mac refused this phone. Pair again from ymux Settings → Phone.")
            } catch WebSocketHostConnection.Failure.unreachable(let details) {
                // Each address and why it failed, so "Offline" can be diagnosed.
                connecting = false; connection = .offline("Details: " + details)
                scheduleRetry()
            } catch {
                connecting = false; connection = .offline(nil)
                scheduleRetry()
            }
            await pull()
        }
    }
    private func scheduleRetry() {
        guard active, retry == nil else { return }
        // While the Mac restarts, try every second, so the phone is back as soon as ymux is.
        let restarting = restart?.isRestarting == true
        let delay = restarting ? 1 : retryDelay
        if !restarting { retryDelay = min(retryDelay * 2, 30) }
        retry = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            retry = nil; connect()
        }
    }

    func refreshUsageLimits() async throws { try await client.refreshUsageLimits() }

    func refresh() async {
        if connection == .connected { try? await client.refresh() } else { retryDelay = 2; connect() }
        await pull()
    }

    // MARK: Goals

    func open(_ goalID: String) async {
        if connection == .connected {
            try? await client.watch(goalID)
            if goals.first(where: { $0.id == goalID })?.unseen == true { await send(.markSeen(HostAPI.GoalRef(goalID: goalID), requestID: UUID().uuidString)) }
        }
        await pull()
    }
    func loadMessage(_ request: MessageRequest) async {
        _ = await client.loadThrough(request.entryID, in: request.goalID)
        await pull()
    }
    func loadOlder(_ goalID: String) async {
        _ = try? await client.loadOlder(goalID)
        await pull()
    }

    func supports(_ feature: HostAPI.Feature) -> Bool { features.contains(feature.rawValue) }
    /// Projects archived on the Mac (#298), which New goal lists only when asked. Without the
    /// feature (an older Mac) none are.
    var archivedProjectIDs: Set<String> { supports(.projectsArchived) ? Set(projects.filter(\.isArchived).map(\.id)) : [] }
    /// Projects and models again when New goal opens, so one archived on the Mac since is left out.
    func reloadChoices() async {
        guard connection == .connected else { return }
        try? await client.loadChoices()
        await pull()
    }
    /// `images` are PNG bytes; the Mac stores them with the goal and links them under the text.
    func reply(_ goalID: String, _ text: String, images: [Data] = []) async {
        await send(.reply(HostAPI.Reply(goalID: goalID, text: text, requestID: UUID().uuidString, attachments: Self.attachments(images))))
    }
    func reply(_ goalID: String, action: String, _ text: String, images: [Data] = [], requestID: String = UUID().uuidString) async {
        await send(.replyToAction(HostAPI.ActionReply(goalID: goalID, action: action, text: text, requestID: requestID, attachments: Self.attachments(images))))
    }
    /// Choice buttons are disabled while a reply to their request is being queued or sent.
    func isSendingActionReply(_ goalID: String, action: String) -> Bool {
        startingChoiceReplies.contains(ActionReplyTarget(goalID: goalID, action: action)) || queue.contains { command in
            guard case .replyToAction(let reply) = command else { return false }
            return reply.goalID == goalID && reply.action == action
        }
    }

    func answerHumanAction(_ goalID: String, action: String, text: String, onSend: ((String) -> Void)? = nil) async {
        guard let goal = goals.first(where: { $0.id == goalID }), goal.status != "done", goal.humanActions.contains(action),
              !isSendingActionReply(goalID, action: action) else { return }
        let target = ActionReplyTarget(goalID: goalID, action: action)
        startingChoiceReplies.insert(target)
        defer { startingChoiceReplies.remove(target) }
        let requestID = UUID().uuidString
        onSend?(requestID)
        await reply(goalID, action: action, text, requestID: requestID)
    }

    private static func attachments(_ images: [Data]) -> [HostAPI.Attachment]? { images.isEmpty ? nil : images.map { HostAPI.Attachment(data: $0) } }
    /// A discussion image, small for the page, from the cache or the Mac. `goalID`
    /// `AttachmentImages.manager` is the goal manager's discussion (#325).
    func thumbnail(goalID: String, path: String) async -> UIImage? {
        await images.thumbnail(goalID: goalID, path: path, fetch: fetch(goalID: goalID, path: path))
    }
    /// The same image as large as the viewer needs.
    func fullImage(goalID: String, path: String) async -> UIImage? {
        await images.full(goalID: goalID, path: path, fetch: fetch(goalID: goalID, path: path))
    }
    /// Whether the Mac sends `goalID`'s discussion images.
    func showsImages(goalID: String) -> Bool {
        goalID == AttachmentImages.quickChat ? supports(.quickChat) : goalID == AttachmentImages.manager ? supports(.managerAttachments) : supports(.goalAttachment)
    }
    private func fetch(goalID: String, path: String) -> @Sendable () async throws -> Data {
        let client = self.client
        if goalID == AttachmentImages.quickChat {
            let id = quickChat?.sessionID
            return { try await client.managerAttachment(path: path, conversationID: id, quick: true) }
        }
        if goalID == AttachmentImages.manager {
            let id = managerConversationID
            return { try await client.managerAttachment(path: path, conversationID: id) }
        }
        return { try await client.attachment(goalID: goalID, path: path) }
    }
    /// Move to Background or out of it (#279), as the Mac's goal menu.
    func setBackground(_ goalID: String, _ background: Bool) async {
        await send(.setBackground(HostAPI.GoalBackground(goalID: goalID, background: background, requestID: UUID().uuidString)))
    }
    /// Move to Group (#373): `groupID` nil takes the goal out of its group.
    func setGroup(_ goalID: String, _ groupID: String?) async {
        await send(.setGroup(HostAPI.GoalGroupChange(goalID: goalID, groupID: groupID, requestID: UUID().uuidString)))
    }
    /// Mark as Done ("done") or Reopen ("active"), as the Mac's buttons.
    func setStatus(_ goalID: String, _ status: String) async {
        await send(.setStatus(HostAPI.GoalStatusChange(goalID: goalID, status: status, requestID: UUID().uuidString)))
    }
    /// Mark as Done's question (#269): the goal's agents running now. Nil when the Mac can't
    /// be asked (offline, an older Mac, or the question failed); Mark as Done then goes
    /// ahead as it always did, which lets them finish.
    func runningAgents(_ goalID: String) async -> [HostAPI.RunningAgent]? {
        guard connection == .connected, MarkDoneQuestion.applies(features) else { return nil }
        return try? await client.runningAgents(goalID)
    }
    /// Mark as Done after the question: Let Them Finish, or Stop Them Too.
    func markDone(_ goalID: String, stopAgents: Bool) async {
        await send(MarkDoneQuestion.command(goalID: goalID, stopAgents: stopAgents, requestID: UUID().uuidString))
    }
    func complete(_ goalID: String, action: String) async {
        await send(.completeAction(HostAPI.ActionCompletion(goalID: goalID, action: action, requestID: UUID().uuidString)))
    }
    /// Reads the Mac's scheduled goals again (the Scheduled tab appearing).
    func loadScheduledGoals() async {
        if connection == .connected { try? await client.loadScheduledGoals() }
        await pull()
    }
    /// The Mac's Run Now: creates the schedule's goal now; its next run doesn't change.
    func runScheduledGoal(_ scheduleID: String) async {
        let run = HostAPI.ScheduledGoalRun(scheduleID: scheduleID, requestID: UUID().uuidString)
        scheduleRuns[scheduleID] = run.requestID
        await send(.runScheduledGoal(run))
    }
    // MARK: Triggers

    /// Reads the Mac's triggers again (the Triggers segment appearing, after a decision).
    func loadTriggers() async {
        guard connection == .connected, supports(.triggers) else { return }
        if let list = try? await client.triggers(), list != triggers { triggers = list }
    }
    /// The user's decision on exactly the version the card shows. Only while connected: the
    /// Mac refuses it if that version is no longer the one waiting. Returns why it failed.
    func decideTrigger(id: String, version: String, decision: String, reason: String?) async -> String? {
        guard connection == .connected else { return "Connect to your Mac to decide." }
        do {
            _ = try await client.decideTrigger(id: id, version: version, decision: decision, reason: reason)
            await loadTriggers()
            return nil
        } catch let failure as HostAPI.Failure { await loadTriggers(); return failure.message }
        catch { return "No answer from your Mac. Check the trigger again before deciding." }
    }
    func runTriggerOnce(_ run: HostAPI.TriggerRunOnce) async -> Result<HostAPI.TriggerRunResult, TriggerRunFailure> {
        guard connection == .connected else { return .failure(.init(message: "Connect to your Mac to run it.")) }
        do { return .success(try await client.runTriggerOnce(run)) }
        catch let failure as HostAPI.Failure { return .failure(.init(message: failure.message)) }
        catch { return .failure(.init(message: "No answer from your Mac.")) }
    }
    /// A `ymux://trigger` link: shows its card in the Scheduled tab.
    func openTrigger(_ url: URL) -> Bool {
        guard let link = HostAPI.triggerLink(url) else { return false }
        triggerRequest = TriggerRequest(id: link.id, version: link.version)
        return true
    }

    /// Opens the goal of a `ymux://goal` link (#478), or says why it can't open here. The Mac lists
    /// only its own goals, and of the finished ones the latest, so one that isn't listed is asked for.
    func openGoal(linked target: GoalReference.Target, _ show: @escaping (String) -> Void) {
        goalLinkRequest?.cancel()
        let id = target.id
        func open(_ goalID: String) {
            messageRequest = target.entryID.map { MessageRequest(goalID: goalID, entryID: $0) }
            show(goalID)
        }
        if let goal = goalMentions[id]?.goalID { open(goal); return }
        let short = GoalReference.short(id)
        guard connection == .connected else {
            goalLinkNotice = "Goal \(short) isn't on this iPhone. Connect to your Mac to look for it."
            return
        }
        goalLinkRequest = Task {
            await self.open(id)
            guard !Task.isCancelled else { return }
            if let goal = goalMentions[id]?.goalID { open(goal) }
            else if connection != .connected { goalLinkNotice = "Couldn't look for goal \(short). Connect to your Mac and try again." }
            else { goalLinkNotice = "Your Mac has no goal \(short) of its own. It may run on one of the Mac's remote hosts: open the link in ymux on your Mac." }
        }
    }
    /// A goal link from outside the app.
    func openGoalLink(_ url: URL) -> Bool {
        guard let target = GoalReference.target(url) else { return false }
        openGoal(linked: target) { [weak self] in self?.goalRequest = $0 }
        return true
    }

    /// Guided reviews open on the Mac. Check the live host before sending the reader there.
    func openReviewLink(_ url: URL) -> Bool {
        guard let id = HostAPI.reviewGuideID(url) else { return false }
        reviewLinkRequest?.cancel()
        guard connection == .connected else {
            reviewLinkNotice = "Connect to your Mac to check whether this review is still available."
            return true
        }
        guard supports(.reviewAvailability) else {
            reviewLinkNotice = "Open this link in ymux on your Mac. This Mac cannot check the link from your iPhone."
            return true
        }
        let client = self.client
        reviewLinkRequest = Task {
            let available = try? await client.reviewIsAvailable(id)
            guard !Task.isCancelled, client === self.client else { return }
            switch available {
            case true?: reviewLinkNotice = "Open this review in ymux on your Mac."
            case false?: reviewLinkNotice = "This review was deleted or is no longer available."
            case nil: reviewLinkNotice = "Couldn't check this review. Connect to your Mac and try again."
            }
        }
        return true
    }

    /// What became of the schedule's latest Run Now from this phone, if there was one.
    func runState(_ scheduleID: String) -> ScheduleRunState? {
        scheduleRuns[scheduleID].flatMap { ScheduleRunState.of($0, queue: queue, outcomes: outcomes) }
    }
    // MARK: Typing into a goal's agent (#396)

    /// Hands the user's exact text to one of the goal's agents, as at its terminal on the Mac.
    /// Only while connected, never queued: the agent was chosen by what it's doing now. After no
    /// answer, sending again with the same `requestID` can't type it twice.
    func promptAgent(goalID: String, sessionID: String, text: String, requestID: String) async -> AgentPromptResult {
        guard connection == .connected else { return .failed("Connect to your Mac to send.") }
        guard supports(.sessionPrompt) else { return .failed("Update ymux on your Mac to send to an agent from here.") }
        do { return .outcome(try await client.promptSession(goalID: goalID, sessionID: sessionID, text: text, requestID: requestID).outcome) }
        catch let failure as HostAPI.Failure { return .failed(failure.message) }
        catch { return .noAnswer }
    }

    func agent(_ id: String, goalID: String) -> HostAPI.AgentStatus? { goals.first { $0.id == goalID }?.agents?.first { $0.id == id } }
    /// The end of an agent's conversation, or with `known` what's new since, once there is something (feature `session.timeline`).
    func agentTimeline(goalID: String, sessionID: String, known: HostAPI.SessionFeedSnapshot?) async throws -> HostAPI.SessionFeedSnapshot {
        try await client.sessionTimeline(goalID: goalID, sessionID: sessionID, known: known)
    }

    /// Answers an agent's approval on a goal (`attention.answer`). Returns why it couldn't.
    func answerApproval(attentionID: String, decision: String, rule: String? = nil, rules: [String]? = nil) async -> String? {
        var body: [String: HostAPI.JSONValue] = ["decision": .string(decision)]
        if let rules { body["rules"] = .array(rules.map(HostAPI.JSONValue.string)) }
        else if let rule, !rule.isEmpty { body["rule"] = .string(rule) }
        return await answerAttention(attentionID, body)
    }
    /// Answers an agent's questions, by question ID.
    func answerRequest(attentionID: String, answers: [String: [String]]) async -> String? {
        await answerAttention(attentionID, ["answers": .object(answers.mapValues { .object(["answers": .array($0.map(HostAPI.JSONValue.string))]) })], gone: "This question is no longer open, so your answer wasn’t sent.")
    }
    /// `gone`: what to say when the request was over before this reached the Mac.
    private func answerAttention(_ id: String, _ body: [String: HostAPI.JSONValue], gone: String? = nil) async -> String? {
        guard connection == .connected else { return "Connect to your Mac to respond." }
        do {
            let result = try await client.answerAttention(attentionID: id, response: .object(body))
            return result.outcome == "gone" ? gone : nil
        } catch let failure as HostAPI.Failure {
            return failure.message
        } catch {
            return "Could not reach your Mac. Try again."
        }
    }

    // MARK: Restarting the Mac's ymux (#289)

    /// What restarting ymux on the Mac would do now. Nil for a Mac that can't (or offline).
    func restartInfo() async throws -> HostAPI.RestartInfo? {
        guard connection == .connected, supports(.hostRestart) else { return nil }
        return try await client.restartInfo()
    }
    /// Asks the Mac's ymux to quit and open again, now: never queued. Returns why it
    /// didn't, or nil once it's restarting; then the phone watches for it to come back.
    func restartMac() async -> String? {
        guard connection == .connected, let from = instanceID else { return "Connect to your Mac first." }
        let version = macVersion ?? ""
        do {
            let result = try await client.restartHost()
            if result.duplicate { restart = .restarted(version: version); return nil }
        } catch let failure as HostAPI.Failure {
            return failure.message
        } catch {
            // No answer: the Mac may have started quitting before it could reply. Watch for it.
        }
        restart = .restarting(since: .now, from: from, version: version)
        retryDelay = 1
        restartWatch?.cancel()
        restartWatch = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.restart?.isRestarting == true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self.pull()
                self.updateRestart(connected: self.connection == .connected)
                if case .offline = self.connection, !self.connecting, self.retry == nil { self.connect() }
            }
        }
        return nil
    }
    private func updateRestart(connected: Bool) {
        guard let current = restart else { return }
        let next = RestartProgress.next(current, connected: connected, instanceID: instanceID, version: macVersion, mac: hostName ?? pairing?.name ?? "your Mac", now: .now)
        if next != current { restart = next }
    }

    // MARK: Goal manager (#280)

    /// Reads the goal manager and its newest posts again (the Manager tab appearing).
    func loadManager(quick: Bool = false) async {
        if connection == .connected { try? await client.loadManager(conversationID: quick ? quickChat?.sessionID : managerConversationID, quick: quick) }
        await pull()
    }
    enum ConversationAction { case open(String), new, close(String) }

    func seeQuickChat(_ id: String) async {
        guard quickChat?.sessionID == id, quickChat?.unseenAt != nil else { return }
        try? await client.editQuickChat(.init(id, action: .seen))
    }

    func changeConversation(_ action: ConversationAction, quick: Bool = false, projectID: String? = nil) async throws {
        guard connection == .connected else { throw HostAPI.Failure(.rejected, "Connect to your Mac to change conversations.") }
        if quick {
            let target: String
            switch action {
            case .new: target = try await client.mutateQuickChat(projectID: projectID)
            case .open(let id): target = id
            case .close(let id): target = try await client.mutateQuickChat(close: id)
            }
            try await client.loadManager(conversationID: target, quick: true)
            await pull()
            return
        }
        switch action {
        case .new: try await client.newManagerConversation()
        case .open(let id): try await client.loadManager(conversationID: id)
        case .close(let id): try await client.closeManagerConversation(id)
        }
        await pull()
    }
    func loadOlderManagerEntries(quick: Bool = false) async {
        _ = try? await client.loadOlderManagerEntries(quick: quick)
        await pull()
    }
    // MARK: Inline apps (#356)

    /// Whether the Mac keeps apps' snapshots and states (feature `apps`).
    var supportsInlineApps: Bool { supports(.inlineApps) }
    /// Text an app put in a reply box: the goal's ID (or `AttachmentImages.manager`) and the text.
    /// The goal's or the goal manager's page adds it to its draft and clears it.
    var composerInsert: ComposerInsert?
    struct ComposerInsert: Equatable { let target: String; let text: String; let id = UUID() }
    func inlineAppSnapshot(_ ref: InlineApp.Ref, snapshot: String) async throws -> Data {
        let client = self.client
        if ref.surface == .quickChat { return try await client.managerAttachment(path: snapshot, conversationID: quickChat?.sessionID, quick: true) }
        if ref.surface == .manager { return try await client.managerAttachment(path: snapshot, conversationID: managerConversationID) }
        return try await client.attachment(goalID: ref.surface.goalID, path: snapshot)
    }
    /// The card reads only whether state exists. It never interprets the app's JSON.
    func inlineAppHasState(_ ref: InlineApp.Ref, snapshot: String) async throws -> Bool {
        try await inlineAppState(ref, snapshot: snapshot) != nil
    }
    func inlineAppState(_ ref: InlineApp.Ref, snapshot: String) async throws -> String? {
        let client = self.client
        await inlineAppWrites[snapshot]?.task.value
        try Task.checkCancellation()
        let saved = try await client.appState(HostAPI.AppRef(ref))
        guard saved.snapshot == snapshot else { throw HostAPI.Failure(.notFound, "This app changed. Reopen it from the conversation.") }
        return saved.state
    }

    /// Finish a departing pane's writes before another pane reads or writes the same app.
    @ObservationIgnored private var inlineAppWrites: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    func saveInlineAppState(_ ref: InlineApp.Ref, snapshot: String, state: String?) {
        let previous = inlineAppWrites[snapshot]?.task
        let client = self.client, id = UUID()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            try? await client.setAppState(HostAPI.AppRef(ref), snapshot: snapshot, state: state)
            if self?.inlineAppWrites[snapshot]?.id == id { self?.inlineAppWrites[snapshot] = nil }
        }
        inlineAppWrites[snapshot] = (id, task)
    }

    func reloadInlineApp(_ ref: InlineApp.Ref, snapshot: String) async throws {
        let client = self.client
        await inlineAppWrites[snapshot]?.task.value
        try await client.reloadApp(HostAPI.AppRef(ref))
        if case .goal(let id) = ref.surface { try await client.watch(id) }
        await pull()
    }

    /// A message to the goal manager: a new turn, or steering while it works. Queued offline.
    /// `images` are PNG bytes (feature `manager.attachments`, #325); the Mac stores them in the
    /// goal manager's folder and links them under the text, as for a goal reply.
    func messageManager(_ text: String, images: [Data] = [], conversationID: String? = nil, quick: Bool = false) async {
        var message = HostAPI.ManagerMessage(text: text, requestID: UUID().uuidString, attachments: Self.attachments(images), conversationID: quick ? conversationID : conversationID ?? managerConversationID)
        if quick { message.quickChat = true }
        await send(.messageManager(message))
    }
    private var startingManagerClears: Set<String> = []
    func showsManagerCommand(_ command: HostClient.Command, quick: Bool = false) -> Bool {
        let managers = quick ? quickChats : self.managers
        let manager = quick ? quickChat : self.manager
        let id: String?
        switch command {
        case .messageManager(let p) where (p.quickChat == true) == quick: id = p.conversationID
        case .clearManager(let p) where (p.quickChat == true) == quick: id = p.conversationID
        default: return false
        }
        // Keep a refused message visible after its conversation was closed on the Mac.
        if let id, managers.contains(where: { $0.sessionID == id }) { return id == manager?.sessionID }
        return manager?.sessionID == managers.first?.sessionID
    }
    func managerClearPending(quick: Bool) -> Bool {
        startingManagerClears.contains((quick ? quickChat?.sessionID : managerConversationID) ?? "") || queue.contains { command in
            if case .clearManager = command { return showsManagerCommand(command, quick: quick) }
            return false
        }
    }

    func managerClearBlocker(quick: Bool) -> String? {
        guard connection == .connected else { return "Clear needs your Mac to be reachable." }
        if managerClearPending(quick: quick) { return "The conversation is being cleared." }
        guard let manager = quick ? quickChat : self.manager else { return "There is no conversation to clear." }
        return manager.clearBlocker
    }

    /// The Mac's Clear: a new conversation and an empty discussion. The Mac keeps the old one
    /// in Past Sessions (#479). Starts while connected.
    @discardableResult
    func clearManager(quick: Bool = false) throws -> String {
        if let blocker = managerClearBlocker(quick: quick) { throw HostAPI.Failure(.rejected, blocker) }
        let id = UUID().uuidString
        let target = quick ? quickChat?.sessionID : managerConversationID
        startingManagerClears.insert(target ?? "")
        Task {
            defer { startingManagerClears.remove(target ?? "") }
            var clear = HostAPI.ManagerClear(requestID: id, conversationID: target)
            if quick { clear.quickChat = true }
            await send(.clearManager(clear))
        }
        return id
    }
    /// Goal manager commands the Mac refused, so their text isn't lost.
    func refusedManagerCommands(quick: Bool) -> [(HostClient.Command, String)] {
        sent.values.compactMap { command in
            guard showsManagerCommand(command, quick: quick), case .failed(let failure)? = outcomes[command.requestID] else { return nil }
            return (command, failure.message)
        }
    }

    func createGoal(title: String, detail: String, projectID: String?, model: String?, newProject: Bool) async {
        await send(.create(HostAPI.NewGoal(title: title, detail: detail, projectIDs: projectID.map { [$0] } ?? [], model: model, newProject: newProject, requestID: UUID().uuidString)))
    }
    private func send(_ command: HostClient.Command) async {
        if case .markSeen = command {} else { sent[command.requestID] = command }
        let client = self.client
        // Queued at once, so it's saved and shown even if sending takes a while.
        Task { await client.send(command) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        await pull()
        await save(wait: false)
    }
    func edit(_ command: HostClient.Command) async {
        try? await client.edit(command); sent[command.requestID] = command
        await pull()
    }
    func remove(_ requestID: String) async {
        try? await client.remove(requestID); sent[requestID] = nil
        await pull()
    }
    /// Commands for this goal refused by the host, so their text isn't lost.
    func refused(_ goalID: String) -> [(HostClient.Command, String)] {
        sent.values.compactMap { command in
            guard command.goalID == goalID, case .failed(let failure)? = outcomes[command.requestID] else { return nil }
            return (command, failure.message)
        }
    }
    func dismissRefused(_ requestID: String) { sent[requestID] = nil; scheduleSave() }
}

/// When Mark as Done asks about running agents (#269), as the Mac does. Only a Mac that
/// can list them and stop them is asked: an older one would silently ignore `stopAgents`.
enum MarkDoneQuestion {
    static func applies(_ features: Set<String>) -> Bool {
        features.contains(HostAPI.Feature.goalRunningAgents.rawValue) && features.contains(HostAPI.Feature.goalStopAgents.rawValue)
    }
    /// Let Them Finish is the plain Mark as Done; Stop Them Too adds `stopAgents`.
    static func command(goalID: String, stopAgents: Bool, requestID: String) -> HostClient.Command {
        .setStatus(HostAPI.GoalStatusChange(goalID: goalID, status: "done", requestID: requestID, stopAgents: stopAgents ? true : nil))
    }
}

/// A Run Now's progress: still to send (or sending), done with the new goal, or refused.
enum ScheduleRunState: Equatable {
    case sending, created(goalID: String?), failed(String)
    static func of(_ requestID: String, queue: [HostClient.Command], outcomes: [String: HostClient.Outcome]) -> ScheduleRunState? {
        switch outcomes[requestID] {
        case .done(let result)?: return .created(goalID: result.goalID)
        case .failed(let failure)?: return .failed(failure.message)
        case nil: return queue.contains { $0.requestID == requestID } ? .sending : nil
        }
    }
}

/// A trigger the Scheduled tab should open, from a link.
struct TriggerRequest: Equatable { var id: String; var version: String?; var token = UUID() }
struct TriggerRunFailure: Error, Equatable { var message: String }
