import Foundation
import YmuxProtocol
#if canImport(Combine)
import Combine
#endif

/// Who sent a request. Transports attach it. A human's commands keep their user-origin
/// semantics; a program that an agent on this host started may only read.
public struct HostCaller: Sendable, Equatable {
    public enum Kind: String, Sendable { case human, agent }
    public var kind: Kind
    /// The transport that authenticated the caller, such as "test", "tailscale" or "ssh".
    public var transport: String
    /// The transport's identity for the caller, once transports attach one.
    public var identity: String?
    public static func human(via transport: String, identity: String? = nil) -> HostCaller { HostCaller(kind: .human, transport: transport, identity: identity) }
}

/// The host API over `Coordinator` (docs/host-api.md): it answers clients' reads,
/// runs their commands through the coordinator's own human-path methods, and sends
/// subscribers coalesced change events. Nothing observes the coordinator until the
/// first `subscribe`, and nothing does after the last subscriber leaves.
@MainActor public final class HostService {
    public let model: Coordinator
    public let hostName: String, ymuxVersion: String, hostID: String
    public let instanceID = UUID().uuidString
    /// Events go out at most this often (about 10 a second).
    public var batchInterval: TimeInterval = 0.1
    /// Done goals `goals.list` includes, most recently finished first.
    public static let recentDoneGoals = 20
    public static let discussionPageLimit = 50

    /// Counts the events sent since this host started; each event is one higher.
    public internal(set) var revision = 0
    private var subscribers: [ObjectIdentifier: HostOutbox] = [:]
    public var subscriberCount: Int { subscribers.count }
    private var observation: AnyCancellable?
    private var sent: [String: HostAPI.GoalSummary] = [:]
    private var sentUsageLimits: HostAPI.UsageLimits?
    private var sentGroups: [HostAPI.GoalGroupInfo] = []
    private var ledgerMarks: [String: (count: Int, lastID: String?)] = [:]
    /// The goal manager as last sent, and where its discussion's events have got to.
    var sentQuickChats: [HostAPI.ManagerState] = []
    var sentManagers: [HostAPI.ManagerState] = []
    var managerMarks: [String: (clears: Int, lastID: String?)] = [:]
    var managerMutations: [String: (operation: String, result: Task<HostAPI.ManagerResult, Error>)] = [:]
    var managerMutationOrder: [String] = []
    /// Entries edited or deleted since the last batch, by goal.
    private var editedEntries: [String: Set<String>] = [:]
    /// `session.prompt`s by request ID (#396), newest last, so a repeat doesn't type its text twice.
    var sessionPrompts: [String: (key: String, task: Task<HostAPI.CommandResult, Error>)] = [:]
    var sessionPromptOrder: [String] = []
    private var batchScheduled = false
    private var lastBatch = Date.distantPast
    /// Main-actor time of each recent batch, in seconds; for tests and the benchmark.
    public private(set) var batchDurations: [TimeInterval] = []
    /// Remote terminals' attachments (HostTerminals.swift); used off the main actor.
    nonisolated let terminals = HostTerminals()
    /// Codex TUIs started for a remote viewer stop this long after the last one detaches.
    public var codexTerminalGrace: TimeInterval = 30
    /// How long `session.timeline` waits for something new.
    var timelineWait: TimeInterval = 25
    private var codexTerminalStops: [String: Task<Void, Never>] = [:]
    /// The terminals this host can show: only a headless host's agents run on its own
    /// pseudo-terminals; the Mac's are in Ghostty surfaces.
    var ptyBackend: PTYTerminalBackend? { model.hostTerminals as? PTYTerminalBackend }
    /// The features this host lists in `hello`.
    var features: [String] {
        HostAPI.features.filter { (![HostAPI.Feature.terminals.rawValue, HostAPI.Feature.terminalAppearance.rawValue].contains($0) || ptyBackend != nil) && ($0 != HostAPI.Feature.hostRestart.rawValue || restarter != nil)
            && ($0 != HostAPI.Feature.goalDeniedCalls.rawValue || allowsDeniedCalls)
            && ($0 != HostAPI.Feature.goalMove.rawValue || acceptsMoves) && ($0 != HostAPI.Feature.goalLocalTasks.rawValue || model.offersLocalTasks)
            && !withheldFeatures.contains($0) }
    }
    /// The host takes part in moving goals to and from a Mac (`move.*`, #307). Only ymuxd
    /// sets it: the Mac app never takes a goal over the network (docs/goal-handover.md).
    public var acceptsMoves = false
    /// A Mac's window can allow this host's denied calls (`goal.allowDeniedCall`, #477). Only ymuxd
    /// sets it: the Mac app's own goals are allowed in its own window, and the phone never asks.
    public var allowsDeniedCalls = false
    /// How the app restarts itself (`host.restart`, #289); only the Mac app sets one.
    public var restarter: HostRestarter?
    /// Features left out of `hello`, so a client can be tested against an older host
    /// (`ymux-probe --phone-fixture`'s `/withhold`). Empty in the app.
    public var withheldFeatures: Set<String> = []

    /// Protocol 2's workspace reads and events (`HostWorkspaceFeed`).
    let workspaceFeed: HostWorkspaceFeed
    public var workspaceSubscriberCount: Int { workspaceFeed.subscriberCount }
    /// How often version 2's batches go out (`batchInterval` is version 1's).
    public var workspaceBatchInterval: TimeInterval { get { workspaceFeed.batchInterval } set { workspaceFeed.batchInterval = newValue } }

    public init(model: Coordinator, hostName: String = ProcessInfo.processInfo.hostName, ymuxVersion: String) {
        self.model = model; self.hostName = hostName; self.ymuxVersion = ymuxVersion
        hostID = Self.hostID(in: model.directory)
        workspaceFeed = HostWorkspaceFeed(model: model)
        terminals.onInput = { [weak model] id, kind in Task { @MainActor in model?.noteTerminalInput(id, kind) } }
        workspaceFeed.includeAgy = { [weak self] in self?.features.contains(HostAPI.Feature.agyHarness.rawValue) == true }
        workspaceFeed.quickChatState = { [weak self] chat in
            guard let self, !self.withheldFeatures.contains(HostAPI.Feature.quickChat.rawValue) else { return nil }
            return self.quickChatState(chat)
        }
        workspaceFeed.includePi = { [weak self] in self?.features.contains(HostAPI.Feature.piHarness.rawValue) == true }
    }

    /// A stable ID for this data directory, kept in `host-id` beside the database.
    nonisolated static func hostID(in directory: URL) -> String {
        let file = directory.appendingPathComponent("host-id")
        if let text = try? String(contentsOf: file, encoding: .utf8), let id = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) { return id.uuidString }
        let id = UUID().uuidString
        try? id.write(to: file, atomically: true, encoding: .utf8)
        return id
    }

    // MARK: Connections

    /// Serves one connection until it closes. Requests are decoded off the main actor
    /// and run one at a time, in order; each response is queued on the main actor, so
    /// it's in order with the events the connection gets.
    @discardableResult public func serve(_ connection: HostConnection, caller: HostCaller) -> Task<Void, Never> {
        let outbox = HostOutbox(connection)
        let state = ConnectionState()
        return Task.detached(priority: .userInitiated) { [weak self] in
            let decoder = HostJSON.decoder()
            while let line = await connection.receive() {
                let request = Self.decode(line, decoder: decoder)
                guard let self else { break }
                // Keys and resizes go straight to the terminal, not behind other requests
                // or through the main actor. Only the connection that attached may type.
                if case .request(let id, let terminal, _) = request, let ok = self.terminalFastPath(terminal, outbox: outbox) {
                    outbox.enqueue(ok ? HostResponse(id: id, result: AnyHostEncodable(value: HostAPI.TerminalRef(terminalID: ""))) : HostResponse(id: id, error: .init(.notFound, "No such terminal")))
                    continue
                }
                // Waits for something new, so the requests after it go ahead. A phone shows one conversation at a time.
                if case .request(_, .sessionTimeline(let p), _) = request, p.wait == true {
                    state.timeline?.cancel()
                    state.timeline = Task { await self.handle(request, caller: caller, state: state, outbox: outbox) }
                    continue
                }
                await self.handle(request, caller: caller, state: state, outbox: outbox)
            }
            state.timeline?.cancel()
            if let self { await self.terminalsClosed(self.terminals.detachAll(outbox)) }
            await self?.clearReviewPresence(state.reviewClientID)
            await self?.unsubscribe(outbox)
            await self?.workspaceFeed.unsubscribe(outbox)
            await self?.updateEntryHook()
        }
    }

    final class ConnectionState {
        var protocolVersion: Int?
        var subscribed = false
        let reviewClientID = UUID().uuidString
        var reviewPresenceSequence = -1
        /// The `session.timeline` request that's waiting.
        var timeline: Task<Void, Never>?
    }

    private func clearReviewPresence(_ id: String) {
        model.reportViewing(client: id, goals: [], reviews: [])
        model.remoteReviewDrafts[id] = nil
    }

    /// A request with its parameters decoded for its method.
    enum Request: Sendable {
        case hello(HostAPI.Hello), subscribe, goalsList, goalGet(HostAPI.GoalRef), discussion(HostAPI.DiscussionQuery)
        case refreshUsageLimits, setUsageLimits(HostAPI.UsageSetting)
        case projects, models, refreshModels, reply(HostAPI.Reply), replyToAction(HostAPI.ActionReply), completeAction(HostAPI.ActionCompletion)
        case create(HostAPI.NewGoal), markSeen(HostAPI.GoalRef), setStatus(HostAPI.GoalStatusChange), attachment(HostAPI.AttachmentQuery)
        case scheduledGoals, runScheduledGoal(HostAPI.ScheduledGoalRun), runningAgents(HostAPI.GoalRef), setBackground(HostAPI.GoalBackground)
        case setFreshLead(HostAPI.GoalFreshLead), dismissBackgroundProblem(HostAPI.BackgroundProblemDismissal)
        case setGroup(HostAPI.GoalGroupChange)
        case editAppArtifact(HostAPI.AppArtifactEdit)
        case pinArtifact(HostAPI.ArtifactPin), removeArtifact(HostAPI.ArtifactRemoval), undoArtifactRemoval(HostAPI.ArtifactUndo)
        case quickChatHistory(HostAPI.ChatHistoryRequest)
        case quickChatList, quickChatNew(HostAPI.ManagerMutation), quickChatClose(HostAPI.ManagerMutation), quickChatEdit(HostAPI.QuickChatEdit)
        case quickChatDiscussion(HostAPI.ManagerDiscussionQuery), quickChatMessage(HostAPI.ManagerMessage), quickChatClear(HostAPI.ManagerClear)
        case quickChatAttachment(HostAPI.ManagerAttachmentQuery)
        case manager(HostAPI.ManagerTarget), managerList, managerNew(HostAPI.ManagerMutation), managerClose(HostAPI.ManagerMutation)
        case managerDiscussion(HostAPI.ManagerDiscussionQuery), managerMessage(HostAPI.ManagerMessage), managerClear(HostAPI.ManagerClear)
        case managerAttachment(HostAPI.ManagerAttachmentQuery)
        case appState(HostAPI.AppRef), appSetState(HostAPI.AppSetState), appReload(HostAPI.AppReload)
        case restartInfo, restart(HostAPI.Restart)
        case sessionPrompt(HostAPI.SessionPrompt)
        case sessionInspect(SessionInspectRequest)
        case sessionFeed(HostAPI.SessionFeedRequest), sessionInterrupt(HostAPI.SessionInterruptRequest), sessionSetPanel(HostAPI.SessionPanel), sessionTimeline(HostAPI.SessionTimelineRequest)
        case triggers, decideTrigger(HostAPI.TriggerDecision), runTriggerOnce(HostAPI.TriggerRunOnce)
        // Version 2.
        case workspace, answer(HostAPI.AttentionAnswer), setStarred(HostAPI.GoalStar)
        case terminalAttach(HostAPI.TerminalAttach), terminalInput(HostAPI.TerminalInput), terminalResize(HostAPI.TerminalResize), terminalDetach(HostAPI.TerminalRef)
        case review(HostReviewRequest)
        case reviewPresence(HostAPI.ReviewPresence), reviewAvailability(HostAPI.ReviewAvailabilityQuery)
        case setModels(HostAPI.ModelSettings)
        case setFreshLeadDefault(HostAPI.FreshLeadDefault)
        case terminalAppearance(HostAPI.TerminalAppearance)
        case move(HostMoveRequest)
        case localTask(HostLocalTaskRequest)
        case allowDeniedCall(HostAPI.DeniedCallPermission)
        /// Reads the sidebar's projection, which must be current first.
        var readsProjection: Bool {
            switch self { case .subscribe, .goalsList, .goalGet: true; default: false }
        }
        /// Changes nothing, so an agent's own program may ask for it.
        var onlyReads: Bool {
            switch self {
            case .hello, .subscribe, .goalsList, .goalGet, .discussion, .projects, .models, .attachment, .scheduledGoals, .runningAgents, .triggers,
                 .quickChatList, .quickChatDiscussion, .quickChatAttachment, .manager, .managerList, .managerDiscussion, .managerAttachment, .appState, .restartInfo, .workspace, .reviewAvailability, .sessionFeed, .sessionInspect, .sessionTimeline: true
            default: false
            }
        }
    }
    private struct OptionalParams<P: Decodable>: Decodable { var params: P? }
    enum Decoded: Sendable { case request(id: String, Request, version: Int), invalid(id: String?, HostAPI.Failure) }

    nonisolated static func decode(_ line: String, decoder: JSONDecoder) -> Decoded {
        let data = Data(line.utf8)
        guard let header = try? decoder.decode(HostRequestHeader.self, from: data) else { return .invalid(id: nil, .init(.badRequest, "A request is one JSON object per line")) }
        guard let id = header.id, !id.isEmpty, let name = header.method else { return .invalid(id: header.id, .init(.badRequest, "A request needs an id and a method")) }
        guard let method = HostAPI.Method(rawValue: name) else { return .invalid(id: id, .init(.unknownMethod, "Unknown method \(name)")) }
        // A malformed explicit target must never silently fall back to the default.
        func optionalParams<P: Decodable>(_ type: P.Type) throws -> P? {
            try decoder.decode(OptionalParams<P>.self, from: data).params
        }
        func params<P: Decodable>(_ type: P.Type) throws -> P { try decoder.decode(HostRequestParams<P>.self, from: data).params }
        do {
            let request: Request
            switch method {
            case .hello: request = .hello((try? params(HostAPI.Hello.self)) ?? HostAPI.Hello(protocols: []))
            case .subscribe: request = .subscribe
            case .goalsList: request = .goalsList
            case .goalGet: request = .goalGet(try params(HostAPI.GoalRef.self))
            case .goalDiscussion: request = .discussion(try params(HostAPI.DiscussionQuery.self))
            case .projectsList: request = .projects
            case .modelsList: request = .models
            case .usageLimitsRefresh: request = .refreshUsageLimits
            case .settingsSetUsageLimits: request = .setUsageLimits(try params(HostAPI.UsageSetting.self))
            case .modelsRefresh: request = .refreshModels
            case .goalReply: request = .reply(try params(HostAPI.Reply.self))
            case .goalReplyToAction: request = .replyToAction(try params(HostAPI.ActionReply.self))
            case .goalCompleteAction: request = .completeAction(try params(HostAPI.ActionCompletion.self))
            case .goalCreate: request = .create(try params(HostAPI.NewGoal.self))
            case .goalMarkSeen: request = .markSeen(try params(HostAPI.GoalRef.self))
            case .workspaceGet: request = .workspace
            case .attentionAnswer: request = .answer(try params(HostAPI.AttentionAnswer.self))
            case .goalSetStatus: request = .setStatus(try params(HostAPI.GoalStatusChange.self))
            case .goalAttachment: request = .attachment(try params(HostAPI.AttachmentQuery.self))
            case .scheduledGoalsList: request = .scheduledGoals
            case .goalRunningAgents: request = .runningAgents(try params(HostAPI.GoalRef.self))
            case .scheduledGoalRunNow: request = .runScheduledGoal(try params(HostAPI.ScheduledGoalRun.self))
            case .goalSetStarred: request = .setStarred(try params(HostAPI.GoalStar.self))
            case .goalSetBackground: request = .setBackground(try params(HostAPI.GoalBackground.self))
            case .goalDismissBackgroundProblem: request = .dismissBackgroundProblem(try params(HostAPI.BackgroundProblemDismissal.self))
            case .goalSetFreshLead: request = .setFreshLead(try params(HostAPI.GoalFreshLead.self))
            case .goalSetGroup: request = .setGroup(try params(HostAPI.GoalGroupChange.self))
            case .goalEditAppArtifact: request = .editAppArtifact(try params(HostAPI.AppArtifactEdit.self))
            case .goalPinArtifact: request = .pinArtifact(try params(HostAPI.ArtifactPin.self))
            case .goalRemoveArtifact: request = .removeArtifact(try params(HostAPI.ArtifactRemoval.self))
            case .goalUndoArtifactRemoval: request = .undoArtifactRemoval(try params(HostAPI.ArtifactUndo.self))
            case .terminalAttach: request = .terminalAttach(try params(HostAPI.TerminalAttach.self))
            case .terminalInput: request = .terminalInput(try params(HostAPI.TerminalInput.self))
            case .terminalResize: request = .terminalResize(try params(HostAPI.TerminalResize.self))
            case .terminalDetach: request = .terminalDetach(try params(HostAPI.TerminalRef.self))
            case .reviewSource, .reviewPullRequest, .reviewMedia, .reviewComment, .reviewReply, .reviewSendKept, .reviewRequestUpdate, .reviewSet, .reviewEdit, .reviewReorder,
                 .reviewPostPlan, .reviewPost, .reviewProofread: request = .review(try HostReviewRequest(method, data: data, decoder: decoder))
            case .reviewPresence: request = .reviewPresence(try params(HostAPI.ReviewPresence.self))
            case .reviewAvailability: request = .reviewAvailability(try params(HostAPI.ReviewAvailabilityQuery.self))
            case .settingsSetModels: request = .setModels(try params(HostAPI.ModelSettings.self))
            case .settingsSetFreshLeadThreshold: request = .setFreshLeadDefault(try params(HostAPI.FreshLeadDefault.self))
            case .terminalSetAppearance: request = .terminalAppearance(try params(HostAPI.TerminalAppearance.self))
            case .quickChatHistory: request = .quickChatHistory(try params(HostAPI.ChatHistoryRequest.self))
            case .quickChatList: request = .quickChatList
            case .quickChatNew: request = .quickChatNew(try params(HostAPI.ManagerMutation.self))
            case .quickChatClose: request = .quickChatClose(try params(HostAPI.ManagerMutation.self))
            case .quickChatEdit: request = .quickChatEdit(try params(HostAPI.QuickChatEdit.self))
            case .quickChatDiscussion: request = .quickChatDiscussion(try params(HostAPI.ManagerDiscussionQuery.self))
            case .quickChatMessage: request = .quickChatMessage(try params(HostAPI.ManagerMessage.self))
            case .quickChatClear: request = .quickChatClear(try params(HostAPI.ManagerClear.self))
            case .quickChatAttachment: request = .quickChatAttachment(try params(HostAPI.ManagerAttachmentQuery.self))
            case .managerList: request = .managerList
            case .managerNew: request = .managerNew(try params(HostAPI.ManagerMutation.self))
            case .managerClose: request = .managerClose(try params(HostAPI.ManagerMutation.self))
            case .managerGet: request = .manager(try optionalParams(HostAPI.ManagerTarget.self) ?? HostAPI.ManagerTarget())
            case .managerDiscussion: request = .managerDiscussion(try optionalParams(HostAPI.ManagerDiscussionQuery.self) ?? HostAPI.ManagerDiscussionQuery())
            case .managerMessage: request = .managerMessage(try params(HostAPI.ManagerMessage.self))
            case .managerClear: request = .managerClear(try params(HostAPI.ManagerClear.self))
            case .managerAttachment: request = .managerAttachment(try params(HostAPI.ManagerAttachmentQuery.self))
            case .appState: request = .appState(try params(HostAPI.AppRef.self))
            case .appSetState: request = .appSetState(try params(HostAPI.AppSetState.self))
            case .appReload: request = .appReload(try params(HostAPI.AppReload.self))
            case .hostRestartInfo: request = .restartInfo
            case .hostRestart: request = .restart(try params(HostAPI.Restart.self))
            case .sessionPrompt: request = .sessionPrompt(try params(HostAPI.SessionPrompt.self))
            case .sessionInspect: request = .sessionInspect(try params(SessionInspectRequest.self))
            case .sessionFeed: request = .sessionFeed(try params(HostAPI.SessionFeedRequest.self))
            case .sessionInterrupt: request = .sessionInterrupt(try params(HostAPI.SessionInterruptRequest.self))
            case .sessionSetPanel: request = .sessionSetPanel(try params(HostAPI.SessionPanel.self))
            case .sessionTimeline: request = .sessionTimeline(try params(HostAPI.SessionTimelineRequest.self))
            case .triggerList: request = .triggers
            case .triggerDecide: request = .decideTrigger(try params(HostAPI.TriggerDecision.self))
            case .triggerRunOnce: request = .runTriggerOnce(try params(HostAPI.TriggerRunOnce.self))
            case .movePreflight, .moveProbe, .moveBegin, .moveStatus, .moveDecide, .moveRead, .moveCommit, .moveOffer, .moveWrite, .moveImport, .moveActivate, .moveCancel:
                request = .move(try HostMoveRequest(method, data: data, decoder: decoder))
            case .localTaskList, .localTaskClaim, .localTaskComplete, .localTaskDecline, .localTaskCancel:
                request = .localTask(try HostLocalTaskRequest(method, data: data, decoder: decoder))
            case .goalAllowDeniedCall: request = .allowDeniedCall(try params(HostAPI.DeniedCallPermission.self))
            }
            return .request(id: id, request, version: method.version)
        } catch { return .invalid(id: id, .init(.badRequest, "Invalid params for \(name): \(error)")) }
    }

    private func handle(_ decoded: Decoded, caller: HostCaller, state: ConnectionState, outbox: HostOutbox) async {
        switch decoded {
        case .invalid(let id, let failure): outbox.enqueue(HostResponse(id: id, error: failure))
        case .request(let id, let request, let version):
            if version > (state.protocolVersion ?? 1) {
                outbox.enqueue(HostResponse(id: id, error: .init(.unknownMethod, "That method needs protocol version \(version)")))
                return
            }
            if request.readsProjection { await projectionReady() }
            do {
                let result = try await execute(request, caller: caller, state: state, outbox: outbox)
                outbox.enqueue(HostResponse(id: id, result: AnyHostEncodable(value: result)))
                if case .terminalAttach(let attach) = request, let attached = result as? HostAPI.TerminalAttached {
                    terminals.start(attached.terminalID, columns: attach.columns, rows: attach.rows)
                }
            } catch let failure as HostAPI.Failure {
                outbox.enqueue(HostResponse(id: id, error: failure))
            } catch {
                outbox.enqueue(HostResponse(id: id, error: .init(.rejected, error.localizedDescription)))
            }
        }
    }

    private func execute(_ request: Request, caller: HostCaller, state: ConnectionState, outbox: HostOutbox) async throws -> any Encodable & Sendable {
        if case .hello(let hello) = request {
            guard let version = hello.protocols.filter(HostAPI.versions.contains).max() else {
                throw HostAPI.Failure(.unsupportedProtocol, "This host speaks protocol versions \(HostAPI.versions)")
            }
            state.protocolVersion = version
            if allowsDeniedCalls, version >= 2, caller.kind == .human { model.noteDeniedCallClient(hasButtons: hello.features?.contains(HostAPI.Feature.goalDeniedCalls.rawValue) == true) }
            return HostAPI.HelloResult(protocol: version, hostName: hostName, ymuxVersion: ymuxVersion, hostID: hostID, instanceID: instanceID, revision: revision, features: features)
        }
        guard state.protocolVersion != nil else { throw HostAPI.Failure(.helloRequired, "Send hello first") }
        guard caller.kind == .human || request.onlyReads else { throw HostAPI.Failure(.forbidden, "Only the user can do this. An agent on this host can read here, but not act as the user.") }
        switch request {
        case .hello: fatalError("handled above")
        case .subscribe:
            state.subscribed = true
            if (state.protocolVersion ?? 1) >= 2 {
                workspaceFeed.subscribe(outbox); updateEntryHook()
                return HostAPI.Subscribed(revision: workspaceFeed.revision)
            }
            subscribe(outbox)
            return HostAPI.Subscribed(revision: revision)
        case .reviewPresence(let presence):
            if presence.sequence > state.reviewPresenceSequence {
                state.reviewPresenceSequence = presence.sequence
                let drafts = Set(presence.drafts.filter { model.reviewGuide($0) != nil })
                model.remoteReviewDrafts[state.reviewClientID] = drafts.isEmpty ? nil : drafts
                let reviews = Set(presence.viewing.filter { model.reviewGuide($0) != nil })
                model.reportViewing(client: state.reviewClientID, goals: [], reviews: reviews)
            }
            return HostAPI.CommandResult(outcome: "updated", duplicate: false)
        case .reviewAvailability(let query):
            return HostAPI.ReviewAvailability(available: model.reviewGuide(query.guideID) != nil)
        case .workspace: return workspaceFeed.workspace()
        case .sessionInspect(let p):
            guard caller.kind == .human else { throw HostAPI.Failure(.forbidden, "Only the user can inspect instructions.") }
            return try await model.inspectSession(p)
        case .sessionFeed(let p): return try await sessionFeed(p, outbox: outbox)
        case .sessionTimeline(let p): return try await sessionTimeline(p)
        case .sessionInterrupt(let p): return try await sessionInterrupt(p)
        case .sessionSetPanel(let p): return try await sessionSetPanel(p)
        case .answer(let p): return try await workspaceFeed.answer(p)
        case .setStarred(let p): return try workspaceFeed.setStarred(p)
        case .goalsList: return goalsList()
        case .goalGet(let ref): return try goalDetail(ref.goalID)
        case .discussion(let query): return try discussion(query)
        case .projects:
            await model.discoverProjectsAsync()
            return HostAPI.Projects(projects: model.projects.map { HostAPI.Project(id: $0.id, name: $0.name, archived: $0.archived) })
        case .refreshUsageLimits:
            guard model.usageLimits != nil else { throw HostAPI.Failure(.rejected, "Usage limits are off on this host.") }
            model.refreshUsageLimits()
            return HostAPI.CommandResult(outcome: "requested", duplicate: false)
        case .setUsageLimits(let setting):
            let duplicate = (model.usageLimits != nil) == setting.enabled
            if !duplicate { model.setUsageLimits(setting.enabled) }
            return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate)
        case .refreshModels:
            let warnings = await model.refreshModelCatalogReportingFailures()
            return HostAPI.Models(models: workspaceFeed.enabledModels().map(HostWorkspaceMapping.model), warnings: warnings.isEmpty ? nil : warnings)
        case .models:
            return HostAPI.Models(models: workspaceFeed.enabledModels().map(HostWorkspaceMapping.model))
        case .reply(let p): return try reply(p)
        case .replyToAction(let p): return try replyToAction(p)
        case .completeAction(let p): return try completeAction(p)
        case .create(let p): return try create(p)
        case .markSeen(let ref):
            guard model.state.goals?.contains(where: { $0.id == ref.goalID }) == true else { throw HostAPI.Failure(.notFound, "No goal \(ref.goalID)") }
            model.markGoalUpdatesSeen(ref.goalID)
            return HostAPI.CommandResult(outcome: "seen", duplicate: false, goalID: ref.goalID)
        case .setStatus(let p): return try setStatus(p)
        case .setBackground(let p): return try setBackground(p)
        case .dismissBackgroundProblem(let p):
            guard features.contains(HostAPI.Feature.goalBackgroundDismiss.rawValue) else {
                throw HostAPI.Failure(.unknownMethod, "This host does not support dismissing background problems.")
            }
            _ = try requestID(p.requestID)
            _ = try goal(p.goalID)
            let dismissed = try model.dismissBackgroundProblem(p.goalID, key: p.key)
            return HostAPI.CommandResult(outcome: "dismissed", duplicate: !dismissed, goalID: p.goalID)
        case .setFreshLead(let p): return try setFreshLead(p)
        case .setGroup(let p): return try setGroup(p)
        case .editAppArtifact(let p):
            guard features.contains(HostAPI.Feature.artifactsApps.rawValue) else { throw HostAPI.Failure(.unknownMethod, "App edits unavailable") }
            return try editArtifact(p.goalID) {
                try model.ensureGoalNotMoving(p.goalID)
                guard try goal(p.goalID).artifacts?.contains(where: { $0.id == p.artifactID && $0.kind == .app }) == true else {
                    throw HostAPI.Failure(.notFound, "Choose an app on this goal")
                }
                if let finished = p.finished, p.title == nil, p.detail == nil {
                    try model.setGoalArtifactsFinished(p.goalID, artifactIDs: [p.artifactID], finished: finished, expectedRevision: p.expectedRevision)
                } else if let title = p.title, let detail = p.detail, p.finished == nil {
                    try model.editGoalArtifact(p.goalID, artifactID: p.artifactID, title: title, link: p.artifactID, detail: detail, expectedRevision: p.expectedRevision)
                } else { throw HostAPI.Failure(.badRequest, "Supply finished or both title and detail") }
                return nil
            }
        case .pinArtifact(let p):
            return try editArtifact(p.goalID) {
                try model.setGoalArtifactPinned(p.goalID, artifactID: p.artifactID, pinned: p.pinned, expectedRevision: p.expectedRevision)
                return nil
            }
        case .removeArtifact(let p):
            return try editArtifact(p.goalID) {
                try model.removeGoalArtifact(p.goalID, artifactID: p.artifactID, expectedRevision: p.expectedRevision)
            }
        case .undoArtifactRemoval(let p):
            return try editArtifact(p.goalID) {
                try model.undoGoalArtifactRemoval(p.goalID, token: p.token)
                return nil
            }
        case .attachment(let q): return try attachment(q)
        case .scheduledGoals: return scheduledGoalsList()
        case .runningAgents(let ref): return try runningAgents(ref.goalID)
        case .sessionPrompt(let p): return try await sessionPrompt(p)
        case .triggers: return model.triggerList()
        case .decideTrigger(let p): return try decideTrigger(p)
        case .runTriggerOnce(let p): return try await runTriggerOnce(p)
        case .runScheduledGoal(let p): return try runScheduledGoal(p)
        case .terminalAttach(let p): return try await attachTerminal(p, outbox: outbox)
        case .terminalDetach(let p):
            if let session = terminals.detach(p.terminalID, outbox: outbox) { terminalsClosed([session]) }
            return p
        case .terminalInput(let p):
            guard terminals.input(p, outbox: outbox) else { throw HostAPI.Failure(.notFound, "No such terminal") }
            return HostAPI.TerminalRef(terminalID: p.terminalID)
        case .terminalResize(let p):
            guard terminals.resize(p, outbox: outbox) else { throw HostAPI.Failure(.notFound, "No such terminal") }
            return HostAPI.TerminalRef(terminalID: p.terminalID)
        case .review(let r): return try await review(r)
        case .setModels(let p): return try setModels(p)
        case .setFreshLeadDefault(let p):
            let duplicate = model.state.settings.newBackgroundGoalThreshold == p.threshold
            if !duplicate { try model.setBackgroundFreshLeadThreshold(p.threshold) }
            return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate)
        case .terminalAppearance(let p):
            guard features.contains(HostAPI.Feature.terminalAppearance.rawValue), let backend = ptyBackend else {
                throw HostAPI.Failure(.rejected, "This host does not accept terminal appearance")
            }
            guard p.background.utf8.count == 6, p.background.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
                throw HostAPI.Failure(.badRequest, "Use six hexadecimal RGB digits for the terminal background")
            }
            let next = HostAPI.TerminalAppearance(background: p.background.lowercased())
            let duplicate = backend.appearance == next
            backend.setAppearance(next)
            return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate)
        case .manager(let target): return try managerResult(target.conversationID)
        case .quickChatHistory(let request): return try await quickChatHistory(request)
        case .quickChatList: return HostAPI.ManagerList(revision: revision, conversations: quickChatStates())
        case .quickChatNew(let p): return try await managerMutation(p, close: false, quick: true)
        case .quickChatClose(let p): return try await managerMutation(p, close: true, quick: true)
        case .quickChatEdit(let p): return try await editQuickChat(p)
        case .quickChatDiscussion(let q): return try managerDiscussion(q, quick: true)
        case .quickChatMessage(let p): return try await messageManager(p, quick: true)
        case .quickChatClear(let p): return try await clearManager(p, quick: true)
        case .quickChatAttachment(let q): return try managerAttachment(q, quick: true)
        case .managerList: return HostAPI.ManagerList(revision: revision, conversations: managerStates())
        case .managerNew(let p): return try await managerMutation(p, close: false)
        case .managerClose(let p): return try await managerMutation(p, close: true)
        case .managerDiscussion(let q): return try managerDiscussion(q)
        case .managerMessage(let p): return try await messageManager(p)
        case .managerClear(let p): return try await clearManager(p)
        case .managerAttachment(let q): return try managerAttachment(q)
        case .appState(let p): return try appState(p)
        case .appSetState(let p): return try appSetState(p)
        case .appReload(let p): return try appReload(p)
        case .restartInfo: return try restartInfo()
        case .restart(let p): return try restart(p, caller: caller)
        case .move(let r): return try await move(r)
        case .localTask(let r): return try localTask(r)
        case .allowDeniedCall(let p): return try allowDeniedCall(p)
        }
    }

    /// The user pressed Allow in a Mac's window (#477). Answered as soon as it's under way: it may
    /// wait for the agent's turn to end, and the workspace shows how it goes.
    private func allowDeniedCall(_ p: HostAPI.DeniedCallPermission) throws -> HostAPI.CommandResult {
        guard features.contains(HostAPI.Feature.goalDeniedCalls.rawValue) else { throw HostAPI.Failure(.unknownMethod, "This host doesn't allow denied calls") }
        _ = try goal(p.goalID)
        let sending = try model.startAllowing(p.goalID, call: p.callID, attempt: p.attempt, similar: p.similar, shown: p.text)
        return HostAPI.CommandResult(outcome: "allowed", duplicate: sending == nil, goalID: p.goalID)
    }

    // MARK: Terminals

    /// Input and resizes handled on the connection's reader: nil for any other request.
    nonisolated private func terminalFastPath(_ request: Request, outbox: HostOutbox) -> Bool? {
        switch request {
        case .terminalInput(let p): return terminals.input(p, outbox: outbox)
        case .terminalResize(let p): return terminals.resize(p, outbox: outbox)
        default: return nil
        }
    }

    /// Attaches this connection to an agent's terminal, starting its program if it isn't
    /// running. Terminal-hosted agents use their own CLI. Codex runs as a client of this host's Codex.
    private func attachTerminal(_ p: HostAPI.TerminalAttach, outbox: HostOutbox) async throws -> HostAPI.TerminalAttached {
        guard let backend = ptyBackend else { throw HostAPI.Failure(.rejected, "This host shows its agents' terminals in its own window") }
        guard let session = model.state.sessions.first(where: { $0.id == p.sessionID && !$0.archived }) else { throw HostAPI.Failure(.notFound, "No such agent") }
        if session.provider == .agy { throw HostAPI.Failure(.rejected, "Antigravity uses Chat UI and has no remote terminal to attach.") }
        if session.usesNativeFeed { throw HostAPI.Failure(.rejected, "This agent uses Chat UI. Update ymux on your Mac to see its conversation.") }
        if session.provider == .pi, !features.contains(HostAPI.Feature.piHarness.rawValue) { throw HostAPI.Failure(.rejected, "Update this host to attach Pi terminals.") }
        guard (2...1000).contains(p.columns), (2...1000).contains(p.rows) else { throw HostAPI.Failure(.badRequest, "A terminal is 2 to 1000 columns and rows") }
        if backend.process(session.id) == nil {
            backend.columns = p.columns; backend.rows = p.rows
            if session.provider.terminalHosted {
                try await backend.launch(session, plan: { [weak model] in
                    guard let model else { throw YmuxError.message("ymux closed") }
                    return try await model.terminalCLILaunchPlan(session.id)
                })
            } else {
                try await backend.launchCodexTerminal(session)
            }
        }
        codexTerminalStops.removeValue(forKey: session.id)?.cancel()
        guard let process = backend.process(session.id) else { throw HostAPI.Failure(.rejected, "The agent's terminal didn't start") }
        return terminals.attach(process, sessionID: session.id, outbox: outbox)
    }

    /// Viewers of these sessions detached: a Codex TUI nobody views stops after a grace
    /// period. Claude Code's process is the agent and keeps running.
    func terminalsClosed(_ sessions: [String]) {
        guard let backend = ptyBackend else { return }
        let viewed = terminals.viewedSessions()
        for id in Set(sessions) where !viewed.contains(id) {
            guard model.state.sessions.first(where: { $0.id == id })?.provider == .codex, backend.process(id) != nil else { continue }
            codexTerminalStops[id]?.cancel()
            let grace = codexTerminalGrace
            codexTerminalStops[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                guard !Task.isCancelled, let self, !self.terminals.viewedSessions().contains(id) else { return }
                self.codexTerminalStops[id] = nil
                self.ptyBackend?.stop(id)
            }
        }
    }

    // MARK: Reads

    public func goalsList() -> HostAPI.GoalsList {
        model.projection.applyIfStale(deferringWhileTyping: true)
        return HostAPI.GoalsList(revision: revision, goals: Array(summaries().values).sorted { $0.order < $1.order }, groups: groupInfos(), usageLimits: model.usageLimits)
    }

    /// The summaries `goals.list` shows: open goals and the most recently finished done ones.
    func summaries() -> [String: HostAPI.GoalSummary] {
        let projection = model.projection
        let order = Dictionary(projection.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let names = Dictionary(model.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let goals = model.state.goals ?? []
        let done = goals.filter { $0.status == "done" }.sorted { ($0.completedAt ?? $0.updatedAt) > ($1.completedAt ?? $1.updatedAt) }.prefix(Self.recentDoneGoals)
        let doneIDs = Set(done.map(\.id))
        var result: [String: HostAPI.GoalSummary] = [:]
        let agents = withheldFeatures.contains(HostAPI.Feature.sessionPrompt.rawValue) ? nil : AgentContext(model)
        for goal in goals where goal.status != "done" || doneIDs.contains(goal.id) {
            guard let summary = projection.goals[goal.id] else { continue }
            result[goal.id] = wireSummary(goal, summary, order: order[goal.id] ?? Int.max, names: names, agents: agents)
        }
        return result
    }

    private func wireSummary(_ goal: Goal, _ s: YmuxCore.GoalSummary, order: Int, names: [String: String], agents: AgentContext? = nil) -> HostAPI.GoalSummary {
        // WorkspaceView looks the lead up by ID using the shared session index.
        let owner = model.view.displayedLead(goal)
        let lead = owner.map { session in
            let phase = model.phase(of: session)
            return HostAPI.Lead(sessionID: session.id, title: session.title, phase: Self.name(phase), phaseTitle: model.view.reconnectNote(session) ?? phase.title)
        }
        let project = s.projectIDs.first
        // The group the sidebar shows it in (#373); an older phone shows those goals in Starred.
        let group = model.projection.shownGroupID(goal.id)
        var summary = HostAPI.GoalSummary(
            id: goal.id, title: s.title, parentID: s.parentID, status: s.status, viewStatus: s.viewStatus,
            phase: Self.name(s.phase), phaseTitle: s.phase.title, needsYouCount: s.needsYouCount, humanActions: goal.humanActions,
            // `unseen` keeps what it meant before #309 (posts or review replies), for the phone and older Macs.
            unseen: goal.unseenUpdateAt != nil || goal.unseenReplyAt != nil, unseenUpdates: goal.unseenUpdateAt != nil, unseenReviewReplies: goal.unseenReplyAt != nil,
            running: s.running, starred: group != nil, attentionNote: s.attentionNote, projectIDs: s.projectIDs,
            projectName: project.map { names[$0] ?? URL(fileURLWithPath: $0).lastPathComponent }, lead: lead, order: order,
            updatedAt: goal.updatedAt, finishedAt: goal.status == "done" ? s.finishedAt : nil,
            lastActivityAt: goal.ledgerEntries?.last(where: { $0.deletedAt == nil })?.createdAt,
            background: s.background, inBackground: model.projection.inBackground(goal.id))
        // #295: the same placement as the Mac's sidebar, with what it counts and why it moved.
        summary.groupID = group
        summary.actionChoices = goal.status == "done" ? nil : Self.wireChoices(goal)
        // #396: the goal's agents, for its page; done goals have none at work.
        if goal.status != "done", !withheldFeatures.contains(HostAPI.Feature.sessionPrompt.rawValue) { summary.agents = agentStatuses(goal, agents ?? AgentContext(model)) }
        if goal.status != "done", !withheldFeatures.contains(HostAPI.Feature.nativeApprovals.rawValue) {
            let requests = wirePendingRequests(goal)
            let approvals = requests.filter(\.isPlain), others = requests.filter { !$0.isPlain }
            if !approvals.isEmpty { summary.pendingApprovals = approvals }
            if !others.isEmpty { summary.pendingRequests = others }
        }
        summary.busy = s.background ? s.busy : nil
        summary.backgroundProblem = s.backgroundProblem
        summary.closedInBackground = s.closedInBackground ? true : nil
        if s.attentionNote != nil, let kind = model.view.attentionNoteProblemKind(goal), goal.backgroundProblems?.contains(where: { $0.kind == kind }) == true {
            summary.attentionNoteInProblem = true
        }
        return summary
    }

    nonisolated static func name(_ phase: GoalPhase) -> String {
        switch phase { case .needsYou: "needsYou"; case .working: "working"; case .waiting: "waiting"; case .idle: "idle"; case .snoozed: "snoozed"; case .done: "done" }
    }
    nonisolated static func name(_ phase: AgentPhase) -> String {
        switch phase { case .needsYou: "needsYou"; case .running: "running"; case .waiting: "waiting"; case .idle: "idle"; case .unknown: "unknown"; case .archived: "archived"; case .history: "history" }
    }

    private func goal(_ id: String) throws -> Goal {
        guard let goal = model.state.goals?.first(where: { $0.id == id }) else { throw HostAPI.Failure(.notFound, "No goal \(id)") }
        return goal
    }

    func goalDetail(_ id: String) throws -> HostAPI.GoalResult {
        let goal = try goal(id)
        model.projection.applyIfStale(deferringWhileTyping: true)
        guard let s = model.projection.goals[id] else { throw HostAPI.Failure(.notFound, "No goal \(id)") }
        let order = model.projection.order.firstIndex(of: id) ?? Int.max
        let names = Dictionary(model.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let owner = model.view.displayedLead(goal)?.id
        let sessions = model.goalCanvasSessions(id).map { session in
            let phase = model.phase(of: session)
            return HostAPI.SessionSummary(id: session.id, title: session.title, isLead: session.id == owner, provider: session.provider.rawValue,
                                          model: session.modelChoice?.model, phase: Self.name(phase), phaseTitle: model.view.reconnectNote(session) ?? phase.title)
        }
        let detail = HostAPI.GoalDetail(
            summary: wireSummary(goal, s, order: order, names: names), detail: goal.detail, workState: model.goalWorkState(goal).rawValue,
            checks: goal.checks.map { HostAPI.Check(id: $0.id, condition: $0.condition, method: $0.method, nextCheck: $0.nextCheck) },
            completionEvidence: goal.completionEvidence,
            artifacts: (goal.artifacts ?? []).map { HostAPI.Artifact(title: $0.title, url: $0.url, finishedAt: $0.finishedAt, pinnedAt: $0.pinnedAt, detail: $0.detail, worktree: $0.worktree, appSnapshot: $0.appSnapshot, appSource: $0.appSource) }, sessions: sessions)
        let editedDescription = goal.ledgerEntries?.first { $0.kind == "description" && $0.editedAt != nil }
        return HostAPI.GoalResult(revision: revision, goal: detail, editedDescription: editedDescription.map(Self.wireEntry))
    }

    nonisolated static func wireEntry(_ e: GoalLedgerEntry) -> HostAPI.Entry {
        var entry = HostAPI.Entry(id: e.id, author: e.author, authorID: e.authorID, kind: e.kind, markdown: e.body, actions: e.actions, quotedAction: e.quotedAction,
                                  createdAt: e.createdAt, editedAt: e.editedAt, deletedAt: e.deletedAt, revision: e.revision ?? 0)
        entry.actionChoices = e.actionChoices.flatMap { $0.isEmpty ? nil : $0 }
        entry.contextResends = e.contextResends
        entry.model = e.model
        return entry
    }
    /// The fixed answers of a goal's open requests, as the wire sends them (#400).
    nonisolated static func wireChoices(_ goal: Goal) -> [String: ActionChoices]? {
        let open = (goal.humanActionChoices ?? [:]).filter { goal.humanActions.contains($0.key) }
        return open.isEmpty ? nil : open
    }

    /// Newest first; `before` pages back, like `ymux_read_goal_ledger`'s `before_id`.
    func discussion(_ query: HostAPI.DiscussionQuery) throws -> HostAPI.Discussion {
        let goal = try goal(query.goalID)
        let entries = goal.ledgerEntries ?? []
        let size = max(1, min(Self.discussionPageLimit, query.limit ?? 20))
        let end: Int
        if let before = query.before {
            guard let index = entries.firstIndex(where: { $0.id == before }) else { throw HostAPI.Failure(.badCursor, "Unknown cursor; read the newest page again") }
            end = index
        } else { end = entries.count }
        let start = max(0, end - size)
        return HostAPI.Discussion(revision: revision, goalID: goal.id, entries: entries[start..<end].reversed().map(Self.wireEntry),
                                  before: start > 0 ? entries[start].id : nil, total: entries.count)
    }

    /// Part of a file the goal's own discussion or description links as `assets/…`: an
    /// image pasted on the Mac (including in the New goal sheet, stored under the draft's
    /// ID) or sent from a phone. Nothing else: not another goal's file, nothing outside the
    /// goal's attachment folder, and no path with `..`, `%`, a backslash or a symbolic link
    /// (`LedgerMarkdown.attachmentFile`, which the Mac uses to hand attachments to agents).
    /// Every refusal is `not_found`, so a caller can't probe what exists.
    func attachment(_ q: HostAPI.AttachmentQuery) throws -> HostAPI.AttachmentChunk {
        if q.artifact == nil, q.path.prefix(5).lowercased() == "file:" {
            return try linkedFile(q)
        }
        let goal = try goal(q.goalID)
        if let artifact = q.artifact {
            // Only a file the goal lists as an artifact, by its exact path: a regular file,
            // no symbolic link anywhere in the path. Every refusal looks the same.
            let missing = HostAPI.Failure(.notFound, "This goal has no file artifact \(artifact)")
            guard let url = (goal.artifacts ?? []).first(where: { $0.url == artifact })?.destination, url.isFileURL else { throw missing }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix("/"), URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path,
                  (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular else { throw missing }
            return try chunk(of: URL(fileURLWithPath: path), goalID: goal.id, path: path, offset: q.offset, length: q.length)
        }
        let missing = HostAPI.Failure(.notFound, "This goal's discussion has no attachment \(q.path)")
        // The description's attachments, and each live entry's, with an agent's apps' snapshots (#356).
        let linked = (InlineApp.snapshot(q.path, belongsTo: .goal(goal.id)) && goal.artifacts?.contains { $0.appSnapshot == q.path } == true)
            || LedgerMarkdown.attachmentTargets(in: goal.detail).contains(q.path)
            || (goal.ledgerEntries ?? []).contains { $0.deletedAt == nil && $0.body.contains(q.path) && LedgerMarkdown.readableTargets($0, surface: .goal(goal.id)).contains(q.path) }
        guard linked,
              let url = LedgerMarkdown.attachmentURL(q.path),
              // Not `goalLedgerAttachmentDirectory`, which creates the folder: a read changes nothing.
              let directory = model.goalLedgerURL(goal.id)?.deletingLastPathComponent(),
              let file = LedgerMarkdown.attachmentFile(url, directory: directory) else { throw missing }
        return try chunk(of: file, goalID: goal.id, path: q.path, offset: q.offset, length: q.length)
    }
    func chunk(of file: URL, goalID: String, path: String, offset: Int?, length: Int?) throws -> HostAPI.AttachmentChunk {
        let offset = offset ?? 0, length = min(length ?? HostAPI.AttachmentChunk.maximumLength, HostAPI.AttachmentChunk.maximumLength)
        guard offset >= 0, length > 0 else { throw HostAPI.Failure(.badRequest, "offset must be 0 or more and length more than 0") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try chunk(from: handle, goalID: goalID, path: path, offset: offset, length: length)
    }

    func chunk(from handle: FileHandle, goalID: String, path: String, offset: Int, length: Int) throws -> HostAPI.AttachmentChunk {
        let size = Int(try handle.seekToEnd())
        guard offset <= size else { throw HostAPI.Failure(.badRequest, "offset is past the end of the file (\(size) bytes)") }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: length) ?? Data()
        let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "heic": "image/heic", "webp": "image/webp"]
        let more = ["pdf": "application/pdf", "html": "text/html", "htm": "text/html", "md": "text/markdown", "txt": "text/plain", "json": "application/json", "svg": "image/svg+xml"]
        return HostAPI.AttachmentChunk(goalID: goalID, path: path, type: types[(path as NSString).pathExtension.lowercased()] ?? more[(path as NSString).pathExtension.lowercased()] ?? "application/octet-stream", size: size, offset: offset, data: data)
    }

    // MARK: Commands

    /// A request ID is a UUID; the command's effect takes it as its identity (its
    /// discussion entry or new goal), so a retry finds that the work is done.
    func requestID(_ value: String) throws -> String {
        guard let id = UUID(uuidString: value) else { throw HostAPI.Failure(.badRequest, "requestID must be a UUID") }
        return id.uuidString
    }
    /// The discussion entry an earlier request with this ID made, and its goal.
    private func entry(_ requestID: String) -> (goalID: String, entry: GoalLedgerEntry)? {
        for goal in model.state.goals ?? [] {
            if let entry = goal.ledgerEntries?.last(where: { $0.id == requestID }) { return (goal.id, entry) }
        }
        return nil
    }
    enum CommandKind { case reply, actionReply, completion }
    /// What an earlier request with this ID did, if one did. The ID names one command:
    /// reusing it for another goal or another kind of command is a conflict.
    private func earlier(_ requestID: String, goalID: String, _ kind: CommandKind) throws -> HostAPI.CommandResult? {
        guard let (goal, entry) = entry(requestID) else { return nil }
        let matches = switch kind {
        case .reply: entry.kind == "reply" && entry.quotedAction == nil && !entry.body.hasPrefix(Self.closedActionPrefix)
        case .actionReply: entry.kind == "reply"
        case .completion: entry.kind == "completion"
        }
        guard goal == goalID, entry.authorID == "human", matches else { throw HostAPI.Failure(.requestConflict, "requestID \(requestID) was already used for another command") }
        let outcome = switch kind {
        case .reply: "sent"
        case .actionReply: entry.quotedAction != nil ? "replied" : "sent_as_message"
        case .completion: "completed"
        }
        return HostAPI.CommandResult(outcome: outcome, duplicate: true, entryID: entry.id, goalID: goalID)
    }
    static let closedActionPrefix = "Reply to an action that had already closed:"

    func reply(_ p: HostAPI.Reply) throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if let done = try earlier(id, goalID: p.goalID, .reply) { return done }
        _ = try goal(p.goalID)
        // Not `postGoalLedgerReply`: the Mac's own reply draft is its client state.
        try withAttachments(p.attachments, goalID: p.goalID, text: p.text) { text in
            try model.sendGoalMessage(p.goalID, text: text, caller: "human", requestID: id)
        }
        return HostAPI.CommandResult(outcome: "sent", duplicate: false, entryID: id, goalID: p.goalID)
    }

    /// When the action closed before the reply arrived, the reply still reaches the
    /// lead, as a goal message that quotes the action.
    func replyToAction(_ p: HostAPI.ActionReply) throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if let done = try earlier(id, goalID: p.goalID, .actionReply) { return done }
        let goal = try goal(p.goalID)
        if goal.humanActions.contains(p.action) {
            try withAttachments(p.attachments, goalID: p.goalID, text: p.text) { text in
                try model.replyToHumanAction(p.goalID, action: p.action, text: text, requestID: id)
            }
            return HostAPI.CommandResult(outcome: "replied", duplicate: false, entryID: id, goalID: p.goalID)
        }
        let quoted = p.action.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
        try withAttachments(p.attachments, goalID: p.goalID, text: p.text) { text in
            try model.sendGoalMessage(p.goalID, text: Self.closedActionPrefix + "\n\n" + quoted + "\n\n" + text, caller: "human", requestID: id)
        }
        return HostAPI.CommandResult(outcome: "sent_as_message", duplicate: false, entryID: id, goalID: p.goalID)
    }

    /// Stores a reply's files and images in the goal's attachment folder, as the Mac's paste does
    /// (`LedgerAttachments`), and passes `send` the text with their links appended. If
    /// anything fails, the stored files are removed again and nothing is sent. A repeated
    /// request never gets here: `earlier` finds its entry first, so nothing is stored twice.
    private func withAttachments(_ attachments: [HostAPI.Attachment]?, goalID: String, text: String, _ send: (String) throws -> Void) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let attachments, !attachments.isEmpty else { return try send(text) }
        try Self.checkAttachments(attachments, allowingFiles: true)
        let directory = try model.goalLedgerAttachmentDirectory(goalID)
        var links: [String] = []
        do {
            for attachment in attachments {
                if let filename = attachment.filename {
                    links.append(try LedgerAttachments.storeFile(attachment.data, named: filename, directory: directory, namespace: goalID))
                } else {
                    links.append(try LedgerAttachments.storePNG(attachment.data, directory: directory, namespace: goalID))
                }
            }
            try send(([text] + links).filter { !$0.isEmpty }.joined(separator: "\n\n"))
        } catch {
            Self.removeStored(links, directory: directory)
            throw error
        }
    }
    /// The wire budget leaves room for base64 and text under the phone's 16 MB message limit.
    /// Manager messages retain their original PNG-only contract.
    static func checkAttachments(_ attachments: [HostAPI.Attachment], allowingFiles: Bool = false) throws {
        guard attachments.count <= HostAPI.Attachment.maximumCount else { throw HostAPI.Failure(.badRequest, "Attach up to \(HostAPI.Attachment.maximumCount) files at a time") }
        var total = 0
        for attachment in attachments {
            guard attachment.data.count <= HostAPI.Attachment.maximumTotalBytes - total else { throw HostAPI.Failure(.badRequest, "A reply's attachments can be up to 11 MB in all") }
            total += attachment.data.count
            if let filename = attachment.filename {
                guard allowingFiles else { throw HostAPI.Failure(.badRequest, "Named files aren't supported here") }
                guard !filename.isEmpty, filename != ".", filename != "..", filename.utf8.count <= 1024 else { throw HostAPI.Failure(.badRequest, "Choose a file with a valid name") }
            } else {
                guard attachment.type == HostAPI.Attachment.png else { throw HostAPI.Failure(.badRequest, "Attachments must be image/png, not \(attachment.type)") }
                try LedgerAttachments.checkPNG(attachment.data)
            }
        }
    }
    /// Takes back the files `links` stored when what they were for was refused.
    static func removeStored(_ links: [String], directory: URL) {
        for target in links.flatMap(LedgerMarkdown.attachmentTargets) {
            let file = directory.appendingPathComponent(target)
            try? FileManager.default.removeItem(at: file)
            // Its folder too when that leaves it empty (a message's own namespace); never a folder with files.
            let folder = file.deletingLastPathComponent()
            if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// The Mac's Mark as Done, Reopen and Snooze (`setGoalStatus`), with its validation:
    /// for example a goal with unfinished subgoals can't be marked done. Only the user
    /// calls the host API, and only the user may close a top-level goal. Setting the status
    /// the goal already has does nothing and answers `duplicate`, so a resend is harmless.
    func setStatus(_ p: HostAPI.GoalStatusChange) throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        let goal = try goal(p.goalID)
        let duplicate = goal.status == p.status && (p.status != "snoozed" || goal.snoozedUntil == p.until)
        if !duplicate {
            if p.status == "done", p.stopAgents == true { try model.markGoalDone(p.goalID, stopAgents: true) }
            else { try model.setGoalStatus(p.goalID, status: p.status, until: p.until) }
        }
        return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate, goalID: p.goalID)
    }

    /// The Mac's Move to Background and Move out of Background (#279). A goal that already
    /// is where it's asked to be answers `duplicate`, so a resend is harmless.
    func setBackground(_ p: HostAPI.GoalBackground) throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        let goal = try goal(p.goalID)
        let duplicate = (goal.background == true) == p.background
        if !duplicate { try model.setGoalBackground(p.goalID, p.background) }
        return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate, goalID: p.goalID)
    }
    /// The Mac's Start a Fresh Lead When Idle (#314). A goal that already has the setting
    /// answers `duplicate`.
    func setFreshLead(_ p: HostAPI.GoalFreshLead) throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        let goal = try goal(p.goalID)
        let duplicate = (p.on == nil || goal.freshLead == p.on) && (p.threshold == nil || goal.freshLeadThreshold == p.threshold)
        try model.setGoalFreshLead(p.goalID, p.on, threshold: p.threshold)
        return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate, goalID: p.goalID)
    }

    /// Move to Group on the phone (#373). The goal goes in the group (out of any other), or
    /// in none; a group that no longer exists is `not_found`.
    func setGroup(_ p: HostAPI.GoalGroupChange) throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        _ = try goal(p.goalID)
        if let group = p.groupID, !model.goalGroups.contains(where: { $0.id == group }) { throw HostAPI.Failure(.notFound, "No group \(group)") }
        let duplicate = model.goalGroupID(ofKey: p.goalID) == p.groupID
        if !duplicate { try model.setGoalGroup(p.goalID, to: p.groupID) }
        return HostAPI.CommandResult(outcome: "updated", duplicate: duplicate, goalID: p.goalID)
    }
    private func editArtifact(_ goalID: String, _ edit: () throws -> UUID?) throws -> HostAPI.ArtifactMutation {
        guard features.contains(HostAPI.Feature.artifactsEdit.rawValue) else { throw HostAPI.Failure(.unknownMethod, "Update ymuxd to pin or remove artifacts.") }
        _ = try goal(goalID)
        let token = try edit()
        return HostAPI.ArtifactMutation(goalRevision: try goal(goalID).revision, undoToken: token)
    }

    /// The sidebar groups as the phone gets them (#373).
    func groupInfos() -> [HostAPI.GoalGroupInfo] { model.goalGroups.map { HostAPI.GoalGroupInfo(id: $0.id, name: $0.name) } }

    func completeAction(_ p: HostAPI.ActionCompletion) throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if let done = try earlier(id, goalID: p.goalID, .completion) { return done }
        let goal = try goal(p.goalID)
        guard goal.humanActions.contains(p.action) else { return HostAPI.CommandResult(outcome: "action_gone", duplicate: false, goalID: p.goalID) }
        try model.completeHumanAction(p.goalID, action: p.action, requestID: id)
        return HostAPI.CommandResult(outcome: "completed", duplicate: false, entryID: id, goalID: p.goalID)
    }

    /// The New goal sheet's path (`createGoal`), without the Mac's own draft.
    func create(_ p: HostAPI.NewGoal) throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if p.spunOffFrom != nil, !features.contains(HostAPI.Feature.goalSideGoals.rawValue) {
            throw HostAPI.Failure(.rejected, "Update this host to create side goals.")
        }
        if let existing = model.state.goals?.first(where: { $0.id == id }) {
            guard existing.title == p.title.trimmingCharacters(in: .whitespacesAndNewlines), existing.spunOffFrom == p.spunOffFrom else { throw HostAPI.Failure(.requestConflict, "requestID \(id) already created another goal") }
            return HostAPI.CommandResult(outcome: "created", duplicate: true, goalID: id)
        }
        guard entry(id) == nil else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
        let choice = try p.model.map { wanted in
            guard let choice = model.availableModelChoices.first(where: { $0.id == wanted }) else { throw HostAPI.Failure(.rejected, "Choose an available model") }
            return choice
        }
        if (choice ?? model.defaultModelChoice)?.provider == .agy, !features.contains(HostAPI.Feature.agyHarness.rawValue) { throw HostAPI.Failure(.rejected, "Update this host to create Antigravity goals.") }
        if (choice ?? model.defaultModelChoice)?.provider == .pi, !features.contains(HostAPI.Feature.piHarness.rawValue) { throw HostAPI.Failure(.rejected, "Update this host to create Pi goals.") }
        var ids: [String] = []
        for project in p.projectIDs where !ids.contains(project) { ids.append(project) }
        guard let workState = GoalWorkState(rawValue: p.workState ?? "agent"), [.agent, .human].contains(workState) else { throw HostAPI.Failure(.badRequest, "workState is agent or human") }
        try model.createGoal(title: p.title, detail: p.detail, projectIDs: ids, workState: workState, humanAction: workState == .human ? p.humanAction ?? "" : "",
                             modelChoice: choice, newProject: ids.isEmpty && p.newProject == true, id: id,
                             background: false, spunOffFrom: p.spunOffFrom)
        return HostAPI.CommandResult(outcome: "created", duplicate: false, goalID: id)
    }

    /// The Mac's Mark as Done question (#269): the goal's lead and workers, and its
    /// subgoals', running now, each with its role and what it's doing as the Mac says it.
    func runningAgents(_ goalID: String) throws -> HostAPI.RunningAgents {
        _ = try goal(goalID)
        let view = model.view
        return HostAPI.RunningAgents(goalID: goalID, agents: model.agentsRunning(finishing: goalID).map { s in
            HostAPI.RunningAgent(sessionID: s.id, title: s.title, role: view.runningAgentRole(s, finishing: goalID), activity: view.runningAgentActivity(s))
        })
    }

    // MARK: Triggers

    /// `trigger.decide`: the user's decision on exactly the version the client showed. A repeat
    /// of a decision already made (the answer was lost) answers `duplicate`.
    func decideTrigger(_ p: HostAPI.TriggerDecision) throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        guard let decision = TriggerDecision(rawValue: p.decision) else { throw HostAPI.Failure(.badRequest, "decision must be approve, reject, revoke or delete") }
        let outcome = ["approve": "approved", "reject": "rejected", "revoke": "revoked", "delete": "deleted"][p.decision]!
        guard p.version.count == 64 else { throw HostAPI.Failure(.badRequest, "version must be the full version the user saw") }
        guard let version = model.triggerVersions.first(where: { $0.triggerID == p.id && $0.version == p.version }) else { throw HostAPI.Failure(.notFound, "No trigger \(p.id) version \(p.version.prefix(8))") }
        if decision == .approve, version.manifest.env != nil, p.understandsEnv != true {
            throw HostAPI.Failure(.rejected, "Update this client to review the host variables before approving this trigger")
        }
        let done = decision == .delete ? version.deleted == true : version.deleted != true && version.status.rawValue == outcome
        if done { return HostAPI.CommandResult(outcome: outcome, duplicate: true) }
        do { try model.decideTrigger(id: p.id, version: version.version, decision: decision, reason: p.reason) }
        catch { throw HostAPI.Failure(.rejected, error.localizedDescription) }
        return HostAPI.CommandResult(outcome: outcome, duplicate: false)
    }

    /// `trigger.runOnce`: the card's Run once. It waits for the script, at most its timeout.
    func runTriggerOnce(_ p: HostAPI.TriggerRunOnce) async throws -> HostAPI.TriggerRunResult {
        if p.understandsEnv != true, model.triggerVersion(id: p.id, version: p.version)?.manifest.env != nil {
            throw HostAPI.Failure(.rejected, "Update this client to review the host variables before running this trigger")
        }
        do { return try await model.runTriggerOnce(p) } catch { throw HostAPI.Failure(.badRequest, error.localizedDescription) }
    }

    // MARK: Scheduled goals

    /// The Mac's Scheduled goals page as data: its schedule and model texts, in its order.
    func scheduledGoalsList() -> HostAPI.ScheduledGoals {
        let defaultModel = model.defaultModelChoice.map { "Default model (\($0.shortLabel))" } ?? "Default model"
        return HostAPI.ScheduledGoals(scheduledGoals: model.scheduledGoals.map { item in
            HostAPI.ScheduledGoal(id: item.id, title: item.title, detail: item.detail, projectIDs: item.projectIDs,
                                  projectName: item.projectIDs.first.map(model.goalProjectName), modelLabel: item.modelChoice?.shortLabel ?? defaultModel,
                                  kind: item.schedule.kind.rawValue, summary: item.schedule.summary(), enabled: item.enabled,
                                  nextRun: item.nextRun, lastRun: item.lastRun, lastGoalID: item.lastGoalID, lastError: item.lastError,
                                  runCount: item.runCount ?? 0, revision: item.revision, background: item.background == true)
        })
    }

    /// A Mac's Settings → Models (#273), which this host then follows for new work: what
    /// `ymux_list_models`, the client's New Goal and leads' workers can use, and the default.
    /// Running agents keep their models. The workspace feed sends the new settings and models.
    func setModels(_ p: HostAPI.ModelSettings) throws -> HostAPI.CommandResult {
        var next = HostWorkspaceMapping.modelSettings(p)
        if !features.contains(HostAPI.Feature.piHarness.rawValue) { next.enabledPi = nil }
        if !features.contains(HostAPI.Feature.agyHarness.rawValue) {
            next.enabledAgy = nil
            if next.defaultModel?.provider == .agy { next.defaultModel = nil }
        }
        guard model.state.settings.clientModels != next else { return HostAPI.CommandResult(outcome: "updated", duplicate: true) }
        model.state.settings.clientModels = next
        try model.persist("settings.clientModels")
        return HostAPI.CommandResult(outcome: "updated", duplicate: false)
    }

    /// The Mac's Run Now (`runScheduledGoalNow`): creates the schedule's goal now, whether
    /// or not the schedule is on, without changing its next run. The new goal's ID is the
    /// request ID, so a repeated request answers `duplicate` instead of creating another.
    func runScheduledGoal(_ p: HostAPI.ScheduledGoalRun) throws -> HostAPI.CommandResult {
        let id = try requestID(p.requestID)
        if model.state.goals?.contains(where: { $0.id == id }) == true { return HostAPI.CommandResult(outcome: "created", duplicate: true, goalID: id) }
        guard entry(id) == nil else { throw HostAPI.Failure(.requestConflict, "requestID \(id) was already used for another command") }
        guard model.scheduledGoals.contains(where: { $0.id == p.scheduleID }) else { throw HostAPI.Failure(.notFound, "No scheduled goal \(p.scheduleID)") }
        let goal = try model.runScheduledGoalNow(p.scheduleID, goalID: id)
        return HostAPI.CommandResult(outcome: "created", duplicate: false, goalID: goal.id)
    }

    /// Brings the projection up to date the way the sidebar does: at once, unless the
    /// user is typing (#121); then after a pause in typing, or once changes have
    /// waited `ViewRefresh.longestDelay`. A client read never adds a rebuild during
    /// typing that the window wouldn't have done anyway.
    func projectionReady() async {
        let projection = model.projection
        projection.applyIfStale(deferringWhileTyping: true)
        let deadline = Date().addingTimeInterval(ViewRefresh.longestDelay + ViewRefresh.pause)
        while projection.isStale, Date() < deadline {
            try? await Task.sleep(nanoseconds: UInt64(ViewRefresh.pause / 5 * 1_000_000_000))
            projection.applyIfStale(deferringWhileTyping: true)
        }
    }

    // MARK: Subscriptions

    private func subscribe(_ outbox: HostOutbox) {
        let key = ObjectIdentifier(outbox)
        guard subscribers[key] == nil else { return }
        if subscribers.isEmpty { startObserving() }
        subscribers[key] = outbox
        updateEntryHook()
    }
    private func unsubscribe(_ outbox: HostOutbox) {
        guard subscribers.removeValue(forKey: ObjectIdentifier(outbox)) != nil, subscribers.isEmpty else { return }
        observation = nil; sent = [:]; ledgerMarks = [:]; editedEntries = [:]; sentManagers = []; sentQuickChats = []; managerMarks = [:]
    }
    /// The coordinator reports in-place discussion edits only while someone listens.
    private func updateEntryHook() {
        let v1 = !subscribers.isEmpty, v2 = workspaceFeed.observing
        guard v1 || v2 else { model.ledgerEntryChanged = nil; return }
        model.ledgerEntryChanged = { [weak self] goalID, entryID in
            guard let self else { return }
            if !self.subscribers.isEmpty { self.editedEntries[goalID, default: []].insert(entryID) }
            if self.workspaceFeed.observing { self.workspaceFeed.entryChanged(goalID: goalID, entryID: entryID) }
        }
    }

    /// The baseline later batches are compared with.
    private func startObserving() {
        model.projection.applyIfStale(deferringWhileTyping: true)
        sent = summaries(); sentGroups = groupInfos(); sentUsageLimits = model.usageLimits
        ledgerMarks = Dictionary(uniqueKeysWithValues: sent.keys.compactMap { id in
            model.state.goals?.first(where: { $0.id == id }).map { (id, ($0.ledgerEntries?.count ?? 0, $0.ledgerEntries?.last?.id)) }
        })
        sentManagers = managerStates(); sentQuickChats = quickChatStates(); managerMarks = currentManagerMarks()
        observation = model.objectWillChange.sink { [weak self] _ in self?.changed() }
    }

    private func changed() {
        guard !batchScheduled else { return }
        batchScheduled = true
        let wait = max(0, lastBatch.addingTimeInterval(batchInterval).timeIntervalSinceNow)
        Task { @MainActor [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            self?.batch()
        }
    }

    /// Sends what changed since the last batch: changed and removed summaries, then
    /// each goal's new discussion entries. While the user types, waits for the
    /// sidebar's own update (`ViewRefresh`), so a subscriber never adds a rebuild.
    func batch() {
        batchScheduled = false
        guard !subscribers.isEmpty else { return }
        let start = ProcessInfo.processInfo.systemUptime
        model.projection.applyIfStale(deferringWhileTyping: true)
        if model.projection.isStale {
            batchScheduled = true
            Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: UInt64(ViewRefresh.pause * 1_000_000_000)); self?.batch() }
            return
        }
        lastBatch = Date()
        let current = summaries()
        let changed = current.values.filter { sent[$0.id] != $0 }.sorted { $0.order < $1.order }
        let removed = sent.keys.filter { current[$0] == nil }.sorted()
        let groups = groupInfos(), groupsChanged = groups != sentGroups
        var appended: [(String, [HostAPI.Entry])] = []
        var marks: [String: (count: Int, lastID: String?)] = [:]
        for goal in model.state.goals ?? [] where current[goal.id] != nil {
            let entries = goal.ledgerEntries ?? []
            marks[goal.id] = (entries.count, entries.last?.id)
            guard let mark = ledgerMarks[goal.id] else { if !entries.isEmpty { appended.append((goal.id, entries.suffix(Self.discussionPageLimit).map(Self.wireEntry))) }; continue }
            guard entries.count > mark.count else { continue }
            // Entries are only ever appended; check the old last one is still in place.
            let from = mark.count > 0 && entries[mark.count - 1].id == mark.lastID ? mark.count : max(0, entries.count - Self.discussionPageLimit)
            appended.append((goal.id, entries[from...].map(Self.wireEntry)))
        }
        sent = current; sentGroups = groups; ledgerMarks = marks
        let usageChanged = sentUsageLimits != model.usageLimits
        sentUsageLimits = model.usageLimits
        if !changed.isEmpty || !removed.isEmpty || groupsChanged || usageChanged {
            revision += 1
            var change = HostAPI.GoalsChanged(revision: revision, changed: changed, removed: removed, groups: groupsChanged ? groups : nil)
            if usageChanged {
                change.usageLimits = sentUsageLimits
                if sentUsageLimits == nil { change.usageLimitsCleared = true }
            }
            send(HostEventMessage(event: HostAPI.Event.goalsChanged.rawValue, params: change))
        }
        for (goalID, entries) in appended {
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.discussionAppended.rawValue, params: HostAPI.DiscussionAppended(revision: revision, goalID: goalID, entries: entries)))
        }
        managerEvents()
        let edited = editedEntries; editedEntries = [:]
        for (goalID, ids) in edited.sorted(by: { $0.key < $1.key }) {
            guard current[goalID] != nil, let goal = model.state.goals?.first(where: { $0.id == goalID }) else { continue }
            let appendedIDs = Set(appended.first { $0.0 == goalID }?.1.map(\.id) ?? [])
            let entries = (goal.ledgerEntries ?? []).filter { ids.contains($0.id) && !appendedIDs.contains($0.id) }.map(Self.wireEntry)
            guard !entries.isEmpty else { continue }
            revision += 1
            send(HostEventMessage(event: HostAPI.Event.discussionChanged.rawValue, params: HostAPI.DiscussionChanged(revision: revision, goalID: goalID, entries: entries)))
        }
        batchDurations.append(ProcessInfo.processInfo.systemUptime - start)
        if batchDurations.count > 1000 { batchDurations.removeFirst(500) }
    }

    /// Returns the current native timeline snapshot for a protocol-driven session (`session.feed`).
    private func sessionFeed(_ p: HostAPI.SessionFeedRequest, outbox: HostOutbox) async throws -> HostAPI.SessionFeedSnapshot {
        guard let session = model.state.sessions.first(where: { $0.id == p.sessionID }) else {
            throw HostAPI.Failure(.notFound, "No such agent")
        }
        workspaceFeed.followFeeds()
        if p.reload == true, session.headless == true, session.provider.canUsePanel {
            await model.reloadSessionFeed(session.id)
        } else {
            await loadFeed(session)
        }
        if p.changes == true { workspaceFeed.readsChanges(outbox, of: session.id) }
        var answer = workspaceFeed.feedLog.whole(session.id, model.liveOutput.feedState(for: session.id))
        answer.meter = model.liveOutput.meterChannel(for: session.id).value
        return answer
    }
    private func loadFeed(_ session: Session) async {
        if session.provider == .agy, model.view.attachesTerminalWhenShown(session), model.canStartWork(provider: .agy) {
            _ = try? await model.ensureAgyACP(session.id)
        }
        // Its history is read once; from then on the feed follows the agent.
        if session.provider != .agy, session.usesNativeFeed { await model.loadSessionFeed(session.id) }
    }
    /// The phone's view of an agent using Chat UI (`session.timeline`). It asks again as soon as it has an answer, so a
    /// slow connection gets fewer, larger steps instead of a queue.
    private func sessionTimeline(_ p: HostAPI.SessionTimelineRequest) async throws -> HostAPI.SessionFeedSnapshot {
        guard let goal = model.state.goals?.first(where: { $0.id == p.goalID }) else { throw HostAPI.Failure(.notFound, "No goal \(p.goalID)") }
        func current() -> Session? { model.goalCanvasSessions(goal.id).first { $0.id == p.sessionID && !$0.isHistoryOnly } }
        guard let session = current() else { throw HostAPI.Failure(.notFound, "That agent isn't one of this goal's") }
        guard session.usesNativeFeed else { throw HostAPI.Failure(.rejected, "This agent runs in its terminal") }
        workspaceFeed.followFeeds()
        await loadFeed(session)
        func state() -> AgentFeedState { model.liveOutput.feedState(for: session.id) }
        func answer() -> HostAPI.SessionFeedSnapshot {
            var snapshot = workspaceFeed.feedLog.recent(session.id, state(), window: Self.timelineWindow, stream: p.stream, after: p.after)
            snapshot.items = snapshot.items.map { $0.compacted() }
            return snapshot
        }
        guard p.wait == true, p.stream != nil, answer().base == state().revision else { return answer() }
        let end = Date().addingTimeInterval(timelineWait)
        while Date() < end, !Task.isCancelled, answer().base == state().revision, current()?.usesNativeFeed == true { try? await Task.sleep(nanoseconds: 200_000_000) }
        // What comes with it, for example the rest of a sentence.
        if answer().base != state().revision { try? await Task.sleep(nanoseconds: 250_000_000) }
        return answer()
    }
    static let timelineWindow = 80

    /// Interrupts a running agent turn (`session.interrupt`).
    private func sessionInterrupt(_ p: HostAPI.SessionInterruptRequest) async throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        guard model.state.sessions.contains(where: { $0.id == p.sessionID && !$0.archived }) else {
            throw HostAPI.Failure(.notFound, "No such agent")
        }
        try await model.interrupt(p.sessionID)
        return HostAPI.CommandResult(outcome: "interrupted", duplicate: false)
    }

    /// The Mac's switch between an agent's terminal and Chat UI (`session.setPanel`).
    private func sessionSetPanel(_ p: HostAPI.SessionPanel) async throws -> HostAPI.CommandResult {
        _ = try requestID(p.requestID)
        guard let session = model.state.sessions.first(where: { $0.id == p.sessionID && !$0.archived }) else { throw HostAPI.Failure(.notFound, "No such agent") }
        guard (session.headless == true) != p.panel else { return HostAPI.CommandResult(outcome: "updated", duplicate: true) }
        if let blocker = model.headlessBlocker(session.id) { throw HostAPI.Failure(.rejected, blocker) }
        try await model.setHeadless(session.id, p.panel)
        return HostAPI.CommandResult(outcome: "updated", duplicate: false)
    }

    /// The goal's agents' open requests as cards, for the iPhone. One without a card stays a status only.
    private func wirePendingRequests(_ goal: Goal) -> [HostAPI.PendingApproval] {
        // The phone lists subgoals separately. Include only this goal's own agents and
        // side chats so one request never appears on both a parent and a child.
        guard !model.attention.isEmpty else { return [] }
        var ids = Set(model.view.goalAssociatedSessions(goal).filter { !$0.archived }.map(\.id))
        for request in model.attention {
            if let chat = model.view.session(request.sessionID), chat.isSideChat, !chat.archived, chat.sideChatGoalID == goal.id {
                ids.insert(chat.id)
            }
        }
        guard !ids.isEmpty else { return [] }
        return wirePendingRequests(sessionIDs: ids)
    }

    func wirePendingRequests(sessionIDs inputIDs: Set<String>) -> [HostAPI.PendingApproval] {
        model.attention.compactMap { request in
            guard inputIDs.contains(request.sessionID), let card = request.card else { return nil }
            let session = model.view.session(request.sessionID)
            return Self.wire(card, request: request, agentName: session.map { model.view.agentName($0) } ?? "Agent", workspace: session?.workspace ?? "")
        }
    }
    static func wire(_ card: AgentRequestCard, request: Attention, agentName: String, workspace: String) -> HostAPI.PendingApproval {
        func shortened(_ path: String) -> String { !workspace.isEmpty && path.hasPrefix(workspace + "/") ? String(path.dropFirst(workspace.count + 1)) : path }
        // Goal summaries go to every client whole, so a phone gets enough of a diff to decide, not all of it.
        var left = 6000
        let listed = 100
        var changes = card.changes.prefix(listed).map { change in
            let diff = AgentRequestCard.clip(change.diff, max(left, 0))
            left -= diff.count
            return HostAPI.PendingApproval.Change(path: shortened(change.path) + (change.movedTo.map { " → " + shortened($0) } ?? ""), kind: change.kind, diff: diff)
        }
        if card.changes.count > listed { changes.append(.init(path: "and \(card.changes.count - listed) more files", kind: "update", diff: "")) }
        let files = changes.map(\.path).joined(separator: "\n")
        var wire = HostAPI.PendingApproval(
            id: request.id, sessionID: request.sessionID, agentName: agentName, method: request.method, title: card.title,
            detail: [card.target, card.detail ?? (files.isEmpty ? nil : files)].compactMap { $0 }.joined(separator: "\n"),
            command: card.command.map { AgentRequestCard.clip($0, 4000) }, path: card.path.map(shortened), bypassSandbox: card.bypassSandbox, reason: card.reason,
            supportsRuleBuilder: card.supportsRuleBuilder,
            suggestions: card.suggestions.isEmpty ? nil : card.suggestions.map { .init(id: $0.id, label: $0.label, pattern: $0.pattern, patterns: $0.patterns) },
            chainedWarning: card.chainedWarning, options: card.options.map { .init(id: $0.id, label: $0.label, style: $0.style, note: $0.note) })
        wire.target = card.target
        wire.kind = card.kind.isEmpty ? nil : card.kind
        wire.folder = card.folder == workspace ? nil : card.folder
        wire.changes = changes.isEmpty ? nil : changes
        wire.questions = card.questions.isEmpty ? nil : card.questions.map { question in
            var row = HostAPI.PendingApproval.Question(id: question.id, text: question.text, choices: question.choices.map { .init(label: $0.label, detail: $0.detail.isEmpty ? nil : $0.detail, preview: $0.preview) }, multiple: question.multiple, secret: question.secret)
            row.onlyChoices = question.onlyChoices ? true : nil; row.placeholder = question.placeholder; row.prefill = question.prefill
            return row
        }
        wire.inTerminal = card.inTerminal ? true : nil
        return wire
    }

    func send<Message: Encodable & Sendable>(_ message: Message) {
        for outbox in subscribers.values { outbox.enqueue(message) }
    }

    /// Waits until every subscriber's queued messages have been written; for tests.
    public func flush() async {
        for outbox in subscribers.values { await outbox.drain() }
        await workspaceFeed.flush()
    }
}
