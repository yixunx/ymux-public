import Foundation
import YmuxProtocol

/// Protocol 2's DTOs (`HostWorkspace.swift`) from the host's state, and the client's
/// `WorkspaceView` back from them (docs/architecture.md, "What a remote host sends").
/// Both directions live here so a field added to one is added to the other.
enum HostWorkspaceMapping {
    // MARK: Host → wire

    static func ref(_ choice: ModelChoice?) -> HostAPI.ModelRef? {
        choice.map { HostAPI.ModelRef(provider: $0.provider.rawValue, model: $0.model, effort: $0.effort) }
    }
    static func model(_ choice: ModelChoice) -> HostAPI.Model {
        HostAPI.Model(id: choice.id, label: choice.label, provider: choice.provider.rawValue, model: choice.model, effort: choice.effort)
    }

    /// A Mac's model settings as it sends them to a remote host (#273).
    static func modelSettings(_ m: ClientModelSettings) -> HostAPI.ModelSettings {
        var settings = HostAPI.ModelSettings(disabled: m.disabled.compactMap { ref($0) }, defaultModel: ref(m.defaultModel), enabledPi: m.enabledPi.map { $0.compactMap { ref($0) } },
                                             enabledAgy: m.enabledAgy.map { $0.compactMap { ref($0) } })
        settings.panelProviders = m.panelProviders?.map(\.rawValue)
        return settings
    }

    static func goal(_ g: Goal) -> HostAPI.WorkspaceGoal {
        let entries = g.ledgerEntries ?? []
        var goal = HostAPI.WorkspaceGoal(
            id: g.id, managerID: g.managerID, automaticOwner: g.automaticOwner == true, ownerModel: ref(g.ownerModelChoice), ownerSetupError: g.ownerSetupError,
            parentGoalID: g.parentGoalID, requiresHumanCompletion: g.requiresHumanCompletion != false, title: g.title, detail: g.detail,
            humanActions: g.humanActions, projectIDs: g.projectIDs ?? [], newProjectRequested: g.newProjectRequested == true, workState: g.workState ?? "agent",
            artifacts: (g.artifacts ?? []).map { HostAPI.WorkspaceArtifact(title: $0.title, url: $0.url, detail: $0.detail, worktree: $0.worktree, updatedAt: $0.updatedAt, addedAt: $0.addedAt, finishedAt: $0.finishedAt, pinnedAt: $0.pinnedAt, appSnapshot: $0.appSnapshot, appSource: $0.appSource) },
            checks: g.checks.map {
                var check = HostAPI.WorkspaceCheck(id: $0.id, condition: $0.condition, method: $0.method, nextCheck: $0.nextCheck, requestedAt: $0.requestedAt, askCount: $0.askCount, pullRequestURL: $0.prWatch?.url)
                check.consecutiveAskFailures = $0.consecutiveAskFailures; check.lastAskFailureAt = $0.lastAskFailureAt
                check.trigger = $0.trigger.map { $0.name + ($0.args.isEmpty ? "" : " · " + $0.args.summary) }
                return check
            },
            completionEvidence: g.completionEvidence, coordinatorResult: g.coordinatorResult, status: g.status, completedAt: g.completedAt,
            snoozedUntil: g.snoozedUntil, unseenUpdateAt: g.unseenUpdateAt, unseenReplyAt: g.unseenReplyAt, starred: g.starred == true,
            revision: g.revision, updatedAt: g.updatedAt, reviewState: g.reviewState, reviewReason: g.reviewReason,
            discussionTotal: entries.count, recentEntries: entries.suffix(HostAPI.recentEntryLimit).map(HostService.wireEntry))
        goal.coordinatorGeneration = g.coordinatorGeneration
        goal.completionEvidenceAt = g.completionEvidenceAt; goal.lastUserFeedbackAt = g.recordedUserFeedbackAt
        goal.reviewGuides = HostReviewMapping.wire(g.reviewGuides); goal.reviewGuideOrder = g.reviewGuideOrder; goal.shownReviewGuideID = g.shownReviewGuideID
        goal.spunOffFrom = g.spunOffFrom
        goal.background = g.background
        goal.checkRetryFailure = g.checkRetryFailure
        goal.checkRetryFailureOccurrence = g.checkRetryFailureOccurrence
        goal.checkAskTurnKey = g.checkAskTurnKey ?? g.checks.compactMap(\.pendingAsk?.turnID).first.map {
            Goal.checkTurnKey(leadID: g.managerID, turnID: $0)
        }
        goal.unboundCheckDispatch = g.hasUnboundCheckDispatch ? true : nil
        goal.dismissedBackgroundProblemKeys = g.dismissedBackgroundProblemKeys
        goal.lastDismissedBackgroundProblemKey = g.lastDismissedBackgroundProblemKey
        goal.backgroundProblems = g.backgroundProblems?.map { HostAPI.BackgroundProblem(kind: $0.kind, key: $0.key, reason: $0.reason, since: $0.since) }
        goal.closedInBackground = g.closedInBackground
        goal.move = g.move
        goal.localTasks = g.localTasks.flatMap { $0.isEmpty ? nil : $0 }
        goal.freshLead = g.freshLead; goal.freshLeadThreshold = g.freshLeadThreshold
        goal.actionChoices = HostService.wireChoices(g)
        goal.deniedCallLinks = g.deniedCallLinks?.mapValues { HostAPI.DeniedCallLink(id: $0.id, delivery: $0.delivery?.rawValue, problem: $0.problem, attempts: $0.attempts) }
        return goal
    }

    @MainActor static func sessions(_ model: Coordinator, quickChatState: (Session) -> HostAPI.ManagerState?) -> [HostAPI.WorkspaceSession] {
        let view = model.view
        return model.state.sessions.map { source in
            var wire = session(source)
            if source.isQuickChat, !source.archived, !source.isHistoryOnly {
                wire.quickChatState = quickChatState(source)
                guard let chat = view.discussionForQuickChat(source.id) else { return wire }
                wire.quickChatEntries = chat.entries.suffix(HostAPI.recentEntryLimit).map(HostService.wireEntry)
                wire.quickChatName = view.quickChatDescription(source.id)
                wire.quickChatConversationID = chat.conversation
                wire.quickChatUnseenAt = chat.unseenAt
                wire.quickChatClears = chat.clears
            }
            return wire
        }
    }

    static func session(_ s: Session) -> HostAPI.WorkspaceSession {
        var session = HostAPI.WorkspaceSession(
            id: s.id, projectID: s.projectID, title: s.title, threadID: s.threadID, model: ref(s.modelChoice), lastModelUsed: s.lastModelUsed,
            manager: s.manager, standalone: s.isStandalone, quickChat: s.quickChat == true, sideChatGoalID: s.sideChatGoalID, goalID: s.goalID,
            coordinatorGoalID: s.coordinatorGoalID, coordinatorGeneration: s.coordinatorGeneration, parentID: s.parentID, workspace: s.workspace,
            readOnly: s.readOnly, intent: s.intent, revision: s.revision, activeTurn: s.activeTurn, activity: s.activity, lastOutcome: s.lastOutcome,
            archived: s.archived, retired: s.isHistoryOnly, unread: s.unread, handoff: s.handoffContext != nil, x: s.x, y: s.y, updatedAt: s.updatedAt)
        session.selfStartedTurnID = s.selfStartedTurnID
        session.reportedTurnID = s.reportedTurnID; session.reportedTurnStatus = s.reportedTurnStatus
        session.panel = s.headless
        session.contextTokens = s.contextTokens; session.replacedReason = s.replacedReason
        session.deniedCalls = s.deniedCalls?.map { HostAPI.DeniedCall(id: $0.id, threadID: $0.threadID, call: $0.call, deniedAt: $0.deniedAt, allowedAt: $0.allowedAt, deniedAgain: $0.deniedAgain) }
        return session
    }

    static func attention(_ a: Attention) -> HostAPI.WorkspaceAttention {
        HostAPI.WorkspaceAttention(id: a.id, sessionID: a.sessionID, method: a.method, params: HostAPI.JSONValue(any: a.params), generation: a.generation, receivedAt: a.receivedAt)
    }

    @MainActor static func hostStatus(_ c: Coordinator) -> HostAPI.HostStatus {
        HostAPI.HostStatus(connection: c.connection, connectionDetail: c.connectionDetail, codexConnected: c.client.connected, claudeInstalled: c.claudeInstalled(),
                           draining: c.hostDraining, busy: c.busy, restoringSessionIDs: c.restoringSessionIDs.sorted(), waitingSessionIDs: c.waitingSessionIDs.sorted(),
                           claudeStartProblems: c.claudeStartProblems, claudeBackgroundTasks: c.claudeBackgroundTasks, restorationStatus: c.sessionRestoration?.status, piInstalled: c.piInstalled(), agyInstalled: c.agyInstallationProblem() == nil, claudeStartingTurns: c.claudeStartingTurns.isEmpty ? nil : c.claudeStartingTurns.sorted())
    }
    @MainActor static func settings(_ c: Coordinator) -> HostAPI.WorkspaceSettings {
        var settings = HostAPI.WorkspaceSettings(metaProject: c.state.settings.metaProject, quickChatProjectID: c.state.settings.quickChatProjectID, defaultModel: ref(c.view.defaultModelChoice))
        settings.quickChatModel = ref(c.state.settings.quickChatModel)
        return settings
    }
    @MainActor static func projects(_ c: Coordinator) -> [HostAPI.WorkspaceProject] {
        c.projects.map { HostAPI.WorkspaceProject(id: $0.id, name: $0.name, suggestedIconID: $0.suggestedIconID, archived: $0.archived) }
    }

    // MARK: Wire → client

    static func choice(_ ref: HostAPI.ModelRef?) -> ModelChoice? {
        ref.flatMap { r in AgentProvider(rawValue: r.provider).map { ModelChoice(provider: $0, model: r.model, effort: r.effort) } }
    }
    /// What a host keeps of a client's model settings: choices of a provider it doesn't know are dropped.
    static func modelSettings(_ m: HostAPI.ModelSettings) -> ClientModelSettings {
        var settings = ClientModelSettings(disabled: m.disabled.compactMap { choice($0) }, defaultModel: choice(m.defaultModel), enabledPi: m.enabledPi.map { $0.compactMap { choice($0) }.filter { $0.provider == .pi } },
                                           enabledAgy: m.enabledAgy.map { $0.compactMap { choice($0) }.filter { $0.provider == .agy } })
        settings.panelProviders = m.panelProviders?.compactMap(AgentProvider.init)
        return settings
    }
    static func ledgerEntry(_ e: HostAPI.Entry) -> GoalLedgerEntry {
        var entry = GoalLedgerEntry(id: e.id, author: e.author, authorID: e.authorID, kind: e.kind, body: e.markdown, actions: e.actions, quotedAction: e.quotedAction,
                                    createdAt: e.createdAt, revision: e.revision, editedAt: e.editedAt, deletedAt: e.deletedAt)
        entry.actionChoices = e.actionChoices
        entry.contextResends = e.contextResends
        entry.model = e.model
        return entry
    }

    /// `entries` oldest first: the goal's whole discussion when the client has it, else its recent entries.
    static func goal(_ d: HostAPI.WorkspaceGoal, entries: [HostAPI.Entry]) -> Goal {
        var g = Goal(managerID: d.managerID, title: d.title)
        g.id = d.id; g.automaticOwner = d.automaticOwner; g.ownerModelChoice = choice(d.ownerModel); g.ownerSetupError = d.ownerSetupError
        g.coordinatorGeneration = d.coordinatorGeneration
        g.spunOffFrom = d.spunOffFrom
        g.parentGoalID = d.parentGoalID; g.requiresHumanCompletion = d.requiresHumanCompletion; g.detail = d.detail; g.humanActions = d.humanActions
        g.projectIDs = d.projectIDs; g.newProjectRequested = d.newProjectRequested ? true : nil; g.workState = d.workState
        g.artifacts = d.artifacts.map { a in
            // The path belongs to the host. Constructing a local file URL can probe autofs (#486).
            var artifact = GoalArtifact(title: a.title, url: a.url, detail: a.detail, updatedAt: a.updatedAt)
            artifact.worktree = a.worktree; artifact.addedAt = a.addedAt; artifact.finishedAt = a.finishedAt; artifact.pinnedAt = a.pinnedAt
            artifact.appSnapshot = a.appSnapshot; artifact.appSource = a.appSource
            return artifact
        }
        g.checks = d.checks.map { c in
            var check = GoalCheck(condition: c.condition, method: c.method, nextCheck: c.nextCheck)
            check.id = c.id; check.requestedAt = c.requestedAt; check.askCount = c.askCount
            check.consecutiveAskFailures = c.consecutiveAskFailures; check.lastAskFailureAt = c.lastAskFailureAt
            return check
        }
        g.completionEvidenceAt = d.completionEvidenceAt; g.lastUserFeedbackAt = d.lastUserFeedbackAt
        g.completionEvidence = d.completionEvidence; g.coordinatorResult = d.coordinatorResult; g.status = d.status; g.completedAt = d.completedAt
        g.snoozedUntil = d.snoozedUntil; g.unseenUpdateAt = d.unseenUpdateAt; g.unseenReplyAt = d.unseenReplyAt; g.starred = d.starred ? true : nil
        g.revision = d.revision; g.updatedAt = d.updatedAt; g.reviewState = d.reviewState; g.reviewReason = d.reviewReason
        g.ledgerEntries = entries.map(ledgerEntry)
        g.reviewGuides = HostReviewMapping.guides(d.reviewGuides); g.reviewGuideOrder = d.reviewGuideOrder; g.shownReviewGuideID = d.shownReviewGuideID
        g.background = d.background == true ? true : nil
        g.checkRetryFailure = d.checkRetryFailure
        g.checkRetryFailureOccurrence = d.checkRetryFailureOccurrence
        g.checkAskTurnKey = d.checkAskTurnKey
        g.dismissedBackgroundProblemKeys = d.dismissedBackgroundProblemKeys
        g.lastDismissedBackgroundProblemKey = d.lastDismissedBackgroundProblemKey
        g.backgroundProblems = d.backgroundProblems.flatMap { $0.isEmpty ? nil : $0.map { BackgroundProblem(kind: $0.kind, key: $0.key, reason: $0.reason, since: $0.since) } }
        g.closedInBackground = d.closedInBackground == true ? true : nil
        g.move = d.move
        g.localTasks = d.localTasks.flatMap { $0.isEmpty ? nil : $0 }
        g.freshLead = d.freshLead; g.freshLeadThreshold = d.freshLeadThreshold
        g.humanActionChoices = d.actionChoices
        g.deniedCallLinks = d.deniedCallLinks?.mapValues { link in
            var l = DeniedCallLink(id: link.id)
            // A state this Mac doesn't know may mean that the agent has the message.
            l.delivery = link.delivery.map { DeniedCallLink.Delivery(rawValue: $0) ?? .unconfirmed }
            l.problem = link.problem; l.attempts = link.attempts
            return l
        }
        g.pruneActionChoices()
        return g
    }

    static func session(_ d: HostAPI.WorkspaceSession) -> Session {
        var s = Session(projectID: d.projectID, title: d.title, workspace: d.workspace, manager: d.manager, readOnly: d.readOnly)
        s.id = d.id; s.threadID = d.threadID; s.modelChoice = choice(d.model); s.lastModelUsed = d.lastModelUsed
        s.standalone = d.standalone; s.quickChat = d.quickChat ? true : nil; s.sideChatGoalID = d.sideChatGoalID; s.goalID = d.goalID
        s.coordinatorGoalID = d.coordinatorGoalID; s.coordinatorGeneration = d.coordinatorGeneration; s.parentID = d.parentID
        s.intent = d.intent; s.revision = d.revision; s.activeTurn = d.activeTurn; s.activity = d.activity; s.lastOutcome = d.lastOutcome
        s.selfStartedTurnID = d.selfStartedTurnID; s.headless = d.panel
        s.reportedTurnID = d.reportedTurnID; s.reportedTurnStatus = d.reportedTurnStatus
        s.archived = d.archived; s.retiredAt = d.retired ? d.updatedAt : nil; s.unread = d.unread; s.handoffContext = d.handoff ? "" : nil
        s.x = d.x; s.y = d.y; s.updatedAt = d.updatedAt
        s.context = d.contextTokens.map { ContextUsage(threadID: d.threadID, tokens: $0, measuredAt: d.updatedAt) }; s.replacedReason = d.replacedReason
        s.deniedCalls = d.deniedCalls?.map { call in
            var c = DeniedCall(id: call.id, threadID: call.threadID, call: call.call, reason: "", deniedAt: call.deniedAt)
            c.allowedAt = call.allowedAt; c.deniedAgain = call.deniedAgain
            return c
        }
        return s
    }

    static func attention(_ d: HostAPI.WorkspaceAttention) -> Attention {
        // The host's wire ID stays there; the client answers by `id`.
        var a = Attention(id: d.id, wireID: d.id, method: d.method, params: d.params.any as? Object ?? [:], sessionID: d.sessionID, generation: d.generation)
        a.receivedAt = d.receivedAt
        return a
    }

    /// The client's view of a remote host's workspace. `settings` is this client's own
    /// (appearance, text sizes); the host's behavior settings are laid over it.
    /// `discussions` holds the goals whose whole discussion is cached (oldest first).
    static func view(_ w: HostAPI.Workspace, discussions: [String: [HostAPI.Entry]], settings base: Settings, connected: Bool, offline: String?) -> WorkspaceView {
        var settings = base
        settings.metaProject = w.settings.metaProject
        settings.quickChatProjectID = w.settings.quickChatProjectID
        settings.quickChatModel = choice(w.settings.quickChatModel)
        settings.defaultModel = choice(w.settings.defaultModel)
        settings.projectRoot = ""
        var snapshot = Snapshot()
        snapshot.settings = settings
        snapshot.sessions = w.sessions.map(session)
        let firstChat = snapshot.sessions.first { $0.isQuickChat && !$0.archived && !$0.isHistoryOnly }?.id
        for wire in w.sessions where wire.quickChat && !wire.archived {
            guard let entries = wire.quickChatEntries else { continue }
            var record = ManagerDiscussion(sessionID: wire.id)
            record.entries = entries.map(ledgerEntry)
            record.conversationID = wire.quickChatConversationID
            record.name = wire.quickChatName
            record.unseenAt = wire.quickChatUnseenAt
            record.clears = wire.quickChatClears
            if wire.id == firstChat { snapshot.quickChatDiscussion = record }
            else { snapshot[additionalChat: wire.id] = record }
        }
        snapshot.goals = w.goals.map { goal($0, entries: discussions[$0.id] ?? $0.recentEntries) }
        snapshot.goalOrder = w.goalOrder
        snapshot.goalPinnedSessionIDs = w.pinnedSessions
        snapshot.projectIcons = w.projectIcons
        snapshot.workspaceBindings = [:]
        snapshot.scheduledGoals = []
        let projects = w.projects.map { Project(name: $0.name, path: $0.id, workspaces: [], suggestedIconID: $0.suggestedIconID, archived: $0.archived) }
        let host = w.host
        // Offline, nothing can start: the view says so the way a disconnected local host does.
        let live = connected
        let view = WorkspaceView(
            state: WorkspaceView.State(snapshot), projects: projects, attention: live ? w.attention.map(attention) : [],
            waitingSessionIDs: Set(host.waitingSessionIDs), claudeBackgroundTasks: host.claudeBackgroundTasks, claudeStartProblems: host.claudeStartProblems,
            restoringSessionIDs: live ? Set(host.restoringSessionIDs) : [], connection: offline ?? host.connection, connectionDetail: offline == nil ? host.connectionDetail : "",
            sessionRestoration: nil, hostDraining: host.draining, busy: host.busy,
            host: WorkspaceView.Host(codexConnected: live && host.codexConnected, claudeInstalled: live && host.claudeInstalled, piInstalled: live && host.piInstalled == true))
        view.storage.host.agyProblem = live && host.agyInstalled == true ? nil : "Antigravity is unavailable on this host."
        view.storage.modelChoices = w.models.compactMap { m in AgentProvider(rawValue: m.provider).map { ModelChoice(provider: $0, model: m.model, effort: m.effort) } }
        view.storage.claudeStartingTurns = Set(host.claudeStartingTurns ?? [])
        view.storage.remote = true
        return view
    }
}
