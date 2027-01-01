import Foundation
import YmuxProtocol

extension Goal {
    var inferredWorkState: GoalWorkState {
        !humanActions.isEmpty ? .human : !checks.isEmpty ? .external : .agent
    }

    var discussionLink: String { GoalReference.markdownLink(title: title, id: id) }
}

public enum GoalWorkState: String, CaseIterable {
    case agent, human, external
    public var label: String {
        switch self {
        case .agent: return "Agent owned"
        case .human: return "Your action"
        case .external: return "External wait"
        }
    }
}

@MainActor extension Coordinator {
    public func goalWorkState(_ goal: Goal) -> GoalWorkState { view.goalWorkState(goal) }
    public func goalOwner(_ goal: Goal) -> Session? { view.goalOwner(goal) }
    func isGoalOwner(_ session: Session, of goal: Goal) -> Bool { view.isGoalOwner(session, of: goal) }
    func applyGoalWorkState(_ goal: inout Goal, args: Object) throws {
        if let value = args["work_state"] {
            guard let value = value as? String, GoalWorkState(rawValue: value) != nil else { throw YmuxError.message("work_state must be agent, human, or external") }
            goal.workState = value
        } else if args["human_actions"] != nil || args["external_checks"] != nil || goal.workState == nil {
            goal.workState = goal.inferredWorkState.rawValue
        }
        if goal.workState == "human", goal.humanActions.isEmpty {
            throw YmuxError.message("work_state=human needs the specific request for the user in human_actions, and this goal has no open action. Send it in the same call, for example work_state=\"human\", human_actions=[\"Review [the PR](https://github.com/o/r/pull/1) and mark the goal done or reply\"]. If you need nothing from the user, use work_state=\"agent\", or \"external\" with external_checks.")
        }
        if goal.workState == "external", goal.checks.isEmpty {
            throw YmuxError.message("work_state=external needs a complete entry in external_checks, and this goal has none: condition, check_method and next_check_at (ISO8601, at least 60 seconds ahead), for example external_checks=[{\"condition\": \"CI passes\", \"check_method\": \"gh pr checks 1\", \"next_check_at\": \"2026-01-01T10:00:00Z\"}]. If you are not waiting on a condition, use work_state=\"agent\".")
        }
    }

    /// Persist human intent without requiring a model or a front-manager session.
    @discardableResult public func createGoal(title: String, detail: String, projectIDs: [String], workState: GoalWorkState = .agent, humanAction: String = "", modelChoice: ModelChoice? = nil, newProject: Bool = false, consumingDraft: NewGoalDraft? = nil, id: String? = nil) throws -> Goal {
        try createGoal(title: title, detail: detail, projectIDs: projectIDs, workState: workState, humanAction: humanAction, modelChoice: modelChoice, newProject: newProject, consumingDraft: consumingDraft, id: id, background: false)
    }
    /// Shared creation for the composer, host API, scheduled runs and side goals.
    @discardableResult func createGoal(title: String, detail: String, projectIDs: [String], workState: GoalWorkState = .agent, humanAction: String = "", modelChoice: ModelChoice? = nil, newProject: Bool = false, consumingDraft: NewGoalDraft? = nil, id: String? = nil, background: Bool, spunOffFrom: String? = nil) throws -> Goal {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200, detail.count <= 8000, humanAction.count <= 2000 else { throw YmuxError.message("Use a title of 1–200 characters and context up to 8000 characters, and an action up to 2000 characters") }
        let projects = try validatedGoalProjects(projectIDs)
        let origin = try spunOffFrom.map { originID in
            guard let origin = state.goals?.first(where: { $0.id == originID && $0.move == nil }), origin.id != id else {
                throw YmuxError.message("The original goal is unavailable on this host")
            }
            return origin
        }
        var goal = Goal(managerID: "", title: title)
        goal.spunOffFrom = origin?.id
        if let id { goal.id = id }  // The host API derives it from a request ID.
        if let modelChoice { goal.ownerModelChoice = try resolveModel(modelChoice) }
        goal.detail = LedgerMarkdown.linkingLocalPaths(detail); goal.projectIDs = projects; goal.parentLinkSource = "explicit"
        if newProject && projects.isEmpty { goal.newProjectRequested = true }
        goal.automaticOwner = true; goal.originManagerID = origin?.originManagerID.flatMap { view.goalManager($0)?.id } ?? topManager?.id; goal.requiresHumanCompletion = true
        if background {
            goal.background = true
            goal.freshLead = state.settings.backgroundFreshLeadDefault
            goal.freshLeadThreshold = state.settings.newBackgroundGoalThreshold
        }
        if workState == .human { goal.humanActions = [LedgerMarkdown.linkingLocalPaths(humanAction.trimmingCharacters(in: .whitespacesAndNewlines))].filter { !$0.isEmpty } }
        try applyGoalWorkState(&goal, args: ["work_state": workState.rawValue])
        initializeLedger(&goal)
        if let consumingDraft {
            guard storedNewGoalDraft == consumingDraft else { throw YmuxError.message("The goal draft changed") }
            try copyNewGoalAttachments(consumingDraft, to: goal)
        }
        let before = state
        let previousDraft = storedNewGoalDraft
        if consumingDraft != nil { storedNewGoalDraft = nil }
        if state.goals == nil { state.goals = [] }
        state.goals?.append(goal)
        if let origin {
            appendGoalLedgerEvent(origin.id, body: "Opened side goal \(goal.discussionLink).", bySystem: true)
            appendGoalLedgerEvent(goal.id, body: "Spun off from \(origin.discussionLink).", bySystem: true)
        }
        if workState == .agent { queueGoalReview(goal.id, reason: "New user goal: read its description and discussion, then begin the authorized work" + (goal.newProjectRequested == true ? ". The user asked for a new project: create one for this goal (new_project_requested)" : "")) }
        do { try persist("goal.created_by_user", unarchiving: projects) } catch { state = before; storedNewGoalDraft = previousDraft; throw error }
        if let consumingDraft { consumedNewGoalDraftIDs.insert(consumingDraft.id); if state.recoveredNewGoalDrafts?[consumingDraft.id] == nil { try? FileManager.default.removeItem(at: newGoalDraftDirectory(consumingDraft)) } }
        scheduleGoalWork(goal.id)
        // A side goal goes in its source's sidebar group (#373).
        if let origin { addSideGoal(goal.id, spunOffFrom: origin.id) }
        return state.goals!.first { $0.id == goal.id }!
    }

    /// An empty or null goal_id is what a model sends for "none": it opens a side goal too (#393).
    nonisolated static func omitsGoalID(_ args: Object) -> Bool {
        guard let value = args["goal_id"], !(value is NSNull) else { return true }
        return (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
    }
    nonisolated static let sideGoalFields = ["title", "detail", "project_ids", "new_project", "provider", "model", "effort", "background"]

    func createSideGoal(lead: Session, args: Object) throws -> Goal {
        guard let originID = lead.coordinatorGoalID else { throw YmuxError.message("Side goals require an assigned lead") }
        let origin = try ownedGoal(originID, managerID: lead.id)
        guard goalIsEffectivelyActive(origin) else { throw YmuxError.message("Resume your goal before opening a side goal") }
        // acknowledge_ids was handled before; goal_id is empty here.
        let extra = args.keys.filter { !Self.sideGoalFields.contains($0) && !["goal_id", "acknowledge_ids"].contains($0) }.sorted()
        guard extra.isEmpty else {
            throw YmuxError.message("ymux_update_goal without goal_id opens a side goal, which takes only title, description (or detail) and optionally project_ids, new_project, provider, model, effort, background and acknowledge_ids. Not accepted here: \(extra.joined(separator: ", ")). Call it again without them; ymux posts the new goal's link in your discussion. To post or change your own goal, make a separate call with its goal_id.")
        }
        guard let detail = args["detail"] as? String else { throw YmuxError.message("Describe the side goal in detail") }
        if detail.count > 8000 { throw YmuxError.message("The side goal's detail is \(detail.count) characters; keep it to 8000. Put longer context in a file and give its absolute path in detail.") }
        guard args["project_ids"] == nil || args["project_ids"] is [String] else { throw YmuxError.message("project_ids must be an array of project IDs") }
        guard args["background"] == nil || args["background"] is Bool else { throw YmuxError.message("background must be true or false") }
        guard args["new_project"] == nil || args["new_project"] is Bool else { throw YmuxError.message("new_project must be true or false") }
        // A new project is for the new goal's own lead to create: a lead can't create projects (#393).
        let newProject = args["new_project"] as? Bool == true
        if newProject, (args["project_ids"] as? [String])?.isEmpty == false { throw YmuxError.message("Pass new_project: true without project_ids (or with []): the side goal's own lead creates the project. To use existing projects, pass project_ids without new_project.") }
        let projects = newProject ? [] : args["project_ids"] as? [String] ?? Array(goalProjectIDs(origin).prefix(1))
        let model = args["provider"] != nil || args["model"] != nil || args["effort"] != nil ? try requestedModel(args) : nil
        return try createGoal(title: string(args["title"]), detail: detail, projectIDs: projects, modelChoice: model, newProject: newProject,
                              background: args["background"] as? Bool == true, spunOffFrom: originID)
    }

    /// Reuse only the bound generation in its current project. Test for an idle
    /// handover before the resume review or follow-up itself makes the lead busy.
    func restoreLeadOnReopen(_ i: Int, now: Date) {
        guard let goal = state.goals?[i] else { return }
        if let j = state.sessions.firstIndex(where: { $0.id == goal.managerID && $0.archived && !$0.isHistoryOnly }) {
            var candidate = state.sessions[j]
            candidate.archived = false
            if isGoalOwner(candidate, of: goal) {
                candidate.goalArchiveRevision = nil
                candidate.revision += 1
                state.sessions[j] = candidate
            }
        }
        if let owner = goalOwner(goal), let reason = freshLeadReason(goal, now: now) {
            markForFreshLead(i, owner: owner, reason: reason)
        }
    }

    /// New goals and user replies enqueue work on the same main actor immediately.
    /// The periodic pass only repairs missed wakeups/reconnection, without model polling.
    func scheduleGoalWork(_ id: String, reopening: Bool = false) {
        guard goalWorkTasks[id] == nil else { goalWorkNeedsPass.insert(id); return }
        goalWorkTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.goalWorkTasks[id] = nil; self.goalWorkNeedsPass.remove(id) }
            repeat {
                do {
                    // Launch skips finished goals. If activity is still Unknown,
                    // reconcile with the provider before sending the resume review.
                    if reopening, let goal = self.view.goal(id), self.goalIsEffectivelyActive(goal),
                       let owner = self.goalOwner(goal), owner.activity == "Unknown", owner.activeTurn == nil,
                       !self.inFlight.contains(owner.id), !self.restoringSessionIDs.contains(owner.id),
                       self.canStartWork(provider: owner.provider) {
                        try await self.restoreIfNeeded(owner.id)
                    }
                    try await self.ensureGoalOwner(id)
                    guard !Task.isCancelled else { return }
                    try await self.deliverGoalFeedback(id)
                    if let goal = self.state.goals?.first(where: { $0.id == id }), let owner = self.goalOwner(goal) {
                        try await self.deliverGoalReviews(to: owner)
                    }
                } catch {
                    if !Task.isCancelled { self.setGoalOwnerError(id, error.localizedDescription) }
                }
            } while !Task.isCancelled && self.goalWorkNeedsPass.remove(id) != nil
        }
    }
    func setGoalOwnerError(_ id: String, _ message: String?) {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), state.goals?[i].ownerSetupError != message else { return }
        state.goals?[i].ownerSetupError = message
        do { try persist("goal.owner_status") } catch { errorMessage = error.localizedDescription }
    }
    func reconcileGoalOwners() async {
        for goal in state.goals ?? [] where goal.status != "done" {
            do {
                try await ensureGoalOwner(goal.id)
                try await deliverGoalFeedback(goal.id)
            } catch { setGoalOwnerError(goal.id, error.localizedDescription) }
        }
    }
    func ensureGoalOwner(_ id: String) async throws {
        guard !provisioningGoals.contains(id),
              let index = state.goals?.firstIndex(where: { $0.id == id }), let goal = state.goals?[index], goal.automaticOwner == true,
              goalIsEffectivelyActive(goal) else { return }
        if let owner = goalOwner(goal) {
            if owner.threadID.isEmpty { throw YmuxError.message("Owner creation was not confirmed. Inspect the existing owner before retrying; no duplicate agent was created.") }
            setGoalOwnerError(id, nil); return
        }
        let hasFeedback = (state.supervisorUpdates ?? []).contains { $0.goalID == id && $0.isUserOrigin }
        let due = goalWorkState(goal) == .external && goal.checks.contains { $0.nextCheck <= Date() }
        let shouldWork = goalWorkState(goal) == .agent || hasFeedback || due
        let oldOwner = state.sessions.first { $0.id == goal.managerID }
        let replacing = oldOwner?.coordinatorGoalID == id
        guard shouldWork || replacing else { return }
        // The lead's own provider decides whether it can start: a Claude lead needs no Codex.
        let (choice, unavailable) = try newLeadModel(goal)
        let resolved: ModelChoice?
        do { resolved = try resolveModel(choice) } catch {
            // A default the catalog can't run says so (#503), rather than that Codex is missing.
            if choice == nil, state.settings.defaultModel != nil, !(state.settings.modelCatalog ?? []).isEmpty { throw error }
            resolved = nil
        }
        let provider = resolved?.provider ?? .codex
        if let problem = providerProblem(provider) { throw YmuxError.message(problem) }
        guard canStartWork(provider: provider) else { return }
        guard goal.reviewState != "sending",
              !(state.supervisorUpdates ?? []).contains(where: { $0.goalID == id && $0.delivery == "sending" }) else {
            throw YmuxError.message("Inspect the unresolved goal delivery before assigning an owner.")
        }
        let reports = goalWorkers(id)
        if let oldOwner, !oldOwner.isHistoryOnly, replacing || !reports.isEmpty || goal.originManagerID == nil {
            guard goalOwnerHasSettled(oldOwner) else {
                setGoalOwnerError(id, "Waiting for the previous owner to finish or reconcile before replacing it."); return
            }
        }
        guard !reports.contains(where: { inFlight.contains($0.id) }) else {
            throw YmuxError.message("Settle this goal's in-flight report dispatch before transferring ownership.")
        }
        _ = try validatedGoalProjects(goalProjectIDs(goal))
        let projectID: String
        if let target = goalExecutionProjectID(goal) { projectID = target }
        else { projectID = try createHomeProject().id }
        guard let project = projects.first(where: { $0.id == projectID }) else { throw YmuxError.message("The goal owner's project is unavailable; restore it or edit the goal's projects.") }
        provisioningGoals.insert(id); defer { provisioningGoals.remove(id) }
        // A previously submitted candidate is reconciled before another is created,
        // even if a project edit arrived while its thread/start was in flight.
        var candidate = state.sessions.first { $0.coordinatorGoalID == id && ($0.coordinatorGeneration ?? 0) > (goal.coordinatorGeneration ?? 0) && !$0.archived }
        if let pending = candidate {
            guard !pending.threadID.isEmpty, pending.activity == "Idle", pending.activeTurn == nil, !inFlight.contains(pending.id) else {
                throw YmuxError.message("Existing owner setup needs reconciliation; no second owner will be created.")
            }
            if pending.projectID != project.id || pending.workspace != project.path {
                let before = state
                if let j = state.sessions.firstIndex(where: { $0.id == pending.id }) { state.sessions[j].archived = true; state.sessions[j].hibernatedAt = nil; state.sessions[j].revision += 1 }
                do { try persist("goal.unused_owner_retained") } catch { state = before; throw error }
                unloadThread(of: pending)
                candidate = nil
            }
        }
        let generation = candidate?.coordinatorGeneration ?? ((state.sessions.filter { $0.coordinatorGoalID == id }.compactMap(\.coordinatorGeneration) + [goal.coordinatorGeneration ?? 0]).max()! + 1)
        let sid: String
        if let candidate { sid = candidate.id }
        else {
            sid = try await createSession(projectID: project.id, title: String(("Goal · " + goal.title).prefix(200)), workspace: project.path,
                manager: true, readOnly: oldOwner?.readOnly ?? false, parentID: goal.originManagerID.flatMap { view.goalManager($0)?.id } ?? oldOwner?.parentID.flatMap { old in state.sessions.first { $0.id == old && !$0.archived }?.id } ?? topManager?.id, select: false,
                coordinatorGoalID: id, coordinatorGeneration: generation, modelChoice: choice)
        }
        guard !Task.isCancelled, let i = state.goals?.firstIndex(where: { $0.id == id }), let current = state.goals?[i],
              current.managerID == goal.managerID, current.coordinatorGeneration == goal.coordinatorGeneration,
              goalExecutionProjectID(current) == project.id, goalIsEffectivelyActive(current),
              current.reviewState != "sending",
              !goalWorkers(id).contains(where: { inFlight.contains($0.id) }),
              let candidate = state.sessions.first(where: { $0.id == sid }),
              !candidate.archived, candidate.activity == "Idle", !candidate.threadID.isEmpty else { return }
        if let oldOwner, replacing, !oldOwner.isHistoryOnly {
            guard let settled = state.sessions.first(where: { $0.id == oldOwner.id }), goalOwnerHasSettled(settled) else { return }
        }
        // User edits arriving during thread/start are retained. Bind to the current
        // goal snapshot, never to the pre-await copy or a second candidate.
        let before = state
        state.goals?[i].originManagerID = current.originManagerID ?? oldOwner?.id ?? topManager?.id
        state.goals?[i].managerID = sid; state.goals?[i].coordinatorGeneration = generation
        state.goals?[i].ownerSetupError = nil; state.goals?[i].revision += 1
        state.goals?[i].ownerReplacementGeneration = nil; state.goals?[i].ownerReplacementModelChoice = nil; state.goals?[i].ownerReplacementReason = nil
        if let unavailable, let choice {
            appendGoalLedgerEvent(id, body: "The new lead runs on \(choice.label), the default model, because the lead's model, \(unavailable.label), \(unavailableReason(unavailable)).", bySystem: true)
        }
        let ids = Set(goalWorkers(id).filter { !$0.isHistoryOnly && $0.parentID == goal.managerID }.map(\.id))
        for j in state.sessions.indices where ids.contains(state.sessions[j].id) { state.sessions[j].parentID = sid; state.sessions[j].revision += 1 }
        for j in (state.supervisorUpdates ?? []).indices where state.supervisorUpdates?[j].goalID == id || (ids.contains(state.supervisorUpdates![j].sourceID) && state.supervisorUpdates?[j].managerID == goal.managerID) {
            state.supervisorUpdates?[j].managerID = sid
        }
        if replacing, let j = state.sessions.firstIndex(where: { $0.id == goal.managerID && !$0.isHistoryOnly }) {
            state.sessions[j].archived = true; state.sessions[j].hibernatedAt = nil; state.sessions[j].revision += 1
            // The old lead keeps why it was replaced, for the agent panel and canvas (#314).
            if let reason = current.ownerReplacementReason ?? (current.ownerReplacementGeneration != nil ? "a manager asked for a new lead" : nil) {
                state.sessions[j].replacedReason = reason
            }
        }
        // Human/external waits retain their lifecycle when only the home changes.
        if goalWorkState(current) == .agent || hasFeedback || due {
            queueGoalReview(id, reason: "Goal owner assigned; read the discussion, previous owner result and existing evidence, then continue authorized work")
        }
        do { try persist("goal.owner_assigned") } catch { state = before; throw error }
        if replacing {
            terminals?.stop(goal.managerID)
            if let old = state.sessions.first(where: { $0.id == goal.managerID }) { unloadThread(of: old) }
        }
        tellClients(.goalLeadReplaced(goalID: id, previousLead: goal.managerID))
        wakeInbox(sid)
    }

    /// The model a new lead of `goal` starts on: the replaced lead's (or the one asked for), else the
    /// goal's own. When that one can't start work any more, because its alias moved to a newer model,
    /// it lost the effort or it was turned off, the default instead, and `unavailable` names it (#503):
    /// a goal must not be left without a lead. Nil means the default. With no default to use, says why.
    func newLeadModel(_ goal: Goal) throws -> (choice: ModelChoice?, unavailable: ModelChoice?) {
        let oldOwner = state.sessions.first { $0.id == goal.managerID }
        let replacing = oldOwner?.coordinatorGoalID == goal.id
        let wanted = replacing ? goal.ownerReplacementModelChoice ?? oldOwner?.modelChoice ?? goal.ownerModelChoice : goal.ownerModelChoice
        // Before the provider's models are known (a first launch), there's nothing to judge it by.
        guard let wanted, !availableModelChoices.contains(wanted),
              (state.settings.modelCatalog ?? []).contains(where: { $0.provider == wanted.provider }) else { return (wanted, nil) }
        guard let fallback = defaultModelChoice else {
            throw YmuxError.message("The lead's model, \(wanted.label), \(unavailableReason(wanted)), and no default model can start a new lead. Choose an enabled default model in Settings → Models.")
        }
        return (fallback, wanted)
    }

    /// Nothing can still be running in a lead that is about to be replaced. A Claude
    /// lead whose terminal disconnected between turns shows "Unknown" but has no
    /// process left, so it counts as settled (#152).
    func goalOwnerHasSettled(_ s: Session) -> Bool {
        let disconnectedNonCodex = s.activity == "Unknown" && (
            (s.provider.terminalHosted && !claudeReady.contains(s.id) && !embeddedAttachments.contains(s.id))
            || (s.provider == .agy && agyACPSessions[s.id] == nil)
        )
        // A closed goal may have had a replacement pending at restart. Its
        // archived thread isn't restored, so it won't receive another Idle event.
        let idle = s.activity == "Idle" || disconnectedNonCodex || (s.archived && s.activity == "Unknown")
        return idle && s.activeTurn == nil && !hasBackgroundWork(s) && !inFlight.contains(s.id) && !isHeldUp(s.id)
            && !externalTerminalIsOpen(s.id) && s.terminalPID == nil
    }
    /// Replace a goal's lead with a new conversation, for example so changed agent
    /// instructions take effect (#152). The current lead stops counting as the owner;
    /// `ensureGoalOwner` waits for it to settle, starts the new lead with its model
    /// (or `modelChoice`), moves its reports and inbox, and archives it. Work state,
    /// human actions and the discussion are unchanged.
    public func replaceGoalOwner(_ id: String, expectedRevision: Int, caller: String = "human", modelChoice: ModelChoice? = nil) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), let goal = state.goals?[i],
              caller == "human" || caller == goal.originManagerID || view.goalManager(caller) != nil else { throw YmuxError.message("Choose a goal you own or delegated") }
        guard goal.automaticOwner == true, goalIsEffectivelyActive(goal) else { throw YmuxError.message("Only an active goal with an automatic lead can have its lead replaced") }
        guard goal.revision == expectedRevision else { throw YmuxError.message("Goal changed; read it and use its current revision (\(goal.revision))") }
        guard let owner = goalOwner(goal) else {
            throw YmuxError.message(goal.ownerReplacementGeneration != nil ? "This goal's lead is already being replaced" : "This goal has no current lead to replace; ymux starts one when the goal has work")
        }
        let choice = try modelChoice.flatMap { try resolveModel($0) }, before = state
        state.goals?[i].ownerReplacementGeneration = owner.coordinatorGeneration
        state.goals?[i].ownerReplacementModelChoice = choice
        state.goals?[i].ownerReplacementReason = nil
        state.goals?[i].revision += 1
        do { try persist("goal.owner_replacement_requested") } catch { state = before; throw error }
        finishInboxWait(owner.id, reason: "A manager is replacing you with a new lead. End this turn; ymux preserves the goal discussion and reports.")
        scheduleGoalWork(id)
    }

    private func runningGoalFeedbackTarget(_ id: String) -> (Goal, Session, String)? {
        guard let goal = state.goals?.first(where: { $0.id == id }), goal.automaticOwner == true,
              goalIsEffectivelyActive(goal), let owner = goalOwner(goal), canStartWork(provider: owner.provider), owner.activity == "Running", let turn = owner.activeTurn,
              !inFlight.contains(owner.id), !sendingReviewsTo.contains(owner.id), !switchingModels.contains(owner.id), !updateIsHeld(owner.id),
              goal.reviewState != "sending", !updateIsSpent(goal), !isHeldUp(owner.id) else { return nil }
        if waitingSessionIDs.contains(owner.id) { wakeInbox(owner.id); return nil }
        return (goal, owner, turn)
    }

    /// The inbox remains durable until acknowledged. Persist delivery before RPC
    /// so a lost steering response cannot cause repeated user instructions.
    func deliverGoalFeedback(_ id: String) async throws {
        guard let (initialGoal, initialOwner, initialTurn) = runningGoalFeedbackTarget(id) else { return }
        if reviewFeedbackRefusedTurn[initialOwner.id] != initialTurn && hasReviewOverflow(initialGoal, manager: initialOwner.id) {
            // Let concurrent review saves finish so one prompt can carry their blocks.
            try await Task.sleep(for: .milliseconds(50))
        }
        if initialOwner.provider == .claude, initialOwner.seenDiscussion != nil || initialOwner.seenReview != nil || initialOwner.readGuides != nil {
            await refreshClaudeCompaction(initialOwner)
        }
        guard let (goal, owner, turn) = runningGoalFeedbackTarget(id) else { return }
        let discussion = (state.supervisorUpdates ?? []).filter { $0.goalID == id && $0.managerID == owner.id && $0.isHumanFeedback && $0.delivery == "pending" }
        let candidate = directReplyMessages(goal, owner: owner, includeReviews: reviewFeedbackRefusedTurn[owner.id] != turn)
        let direct = candidate.flatMap { directReplyPrompt(goal, owner: owner, messages: $0, running: true) }
        // Older discussion messages can still steer with an inbox pointer. Review
        // feedback only steers when it fits inline, as it does for an idle lead.
        let messages = direct == nil ? discussion : candidate ?? []
        guard !messages.isEmpty else { return }
        let ids = Set(messages.map(\.id)), before = state
        let reviews = messages.filter(Self.isInlineReview)
        let reviewEventIDs = Set(reviews.compactMap(\.reviewEventID))
        let steeringDiscussion = messages.contains(where: \.isHumanFeedback)
        for i in (state.supervisorUpdates ?? []).indices where ids.contains(state.supervisorUpdates![i].id) { state.supervisorUpdates?[i].delivery = "sending" }
        if let i = state.goals?.firstIndex(where: { $0.id == id }) {
            state.goals?[i].reviewState = "sending"
            for j in (goal.reviewEvents ?? []).indices {
                let event = goal.reviewEvents![j]
                guard event.delivery == "pending" else { continue }
                let isReview = Self.reviewReasons.contains { event.reason.hasPrefix($0) }
                if reviewEventIDs.contains(event.id) || (steeringDiscussion && !isReview && Self.isUserReplyReview(event.reason)) {
                    state.goals?[i].reviewEvents?[j].delivery = "sending"
                }
            }
        }
        sendingReviewsTo.insert(owner.id); defer { sendingReviewsTo.remove(owner.id) }
        do { try persist("goal.feedback_steering") } catch { state = before; throw error }
        let lastReceipt = state.receipts.last(where: { $0.sessionID == owner.id })?.id
        do {
            let acceptedTurn = try await steerTurn(owner.id, text: withResendNote(owner.id, direct?.text ?? "New user feedback for goal \(id); inbox message IDs: \(messages.map(\.id).joined(separator: ", ")). Read and incorporate it now under your goal-review instructions."))
            updateRetry[owner.id] = nil; uncertainSessions.remove(owner.id)
            if let direct { completeDirectReply(owner: owner.id, direct.carried) }
            for i in (state.supervisorUpdates ?? []).indices where ids.contains(state.supervisorUpdates![i].id) { state.supervisorUpdates?[i].delivery = "delivered" }
            // A terminal plugin may have submitted into a new turn in the same conversation.
            let current = state.sessions.first { $0.id == owner.id }
            let deliveredTurn = acceptedTurn ?? current?.activeTurn ?? current?.reportedTurnID
            bindGoalReviewEvents(id, through: goal.reviewGeneration, turnID: deliveredTurn, outcome: "delivered")
            if let i = state.goals?.firstIndex(where: { $0.id == id }), let updated = state.goals?[i], updated.reviewState == "sending" {
                let pendingEvents = (updated.reviewEvents ?? []).contains { $0.delivery == "pending" }
                state.goals?[i].reviewState = pendingEvents || updated.reviewGeneration != goal.reviewGeneration ? "pending" : "none"
            }
            try persist("goal.feedback_steered")
        } catch {
            // Refused, or taken as not delivered when its outcome is unknown (#406): it goes out again.
            let refused = nothingDelivered(error, to: owner.id, lastReceipt: lastReceipt)
            returnToPending(owner.id, goals: [id], messages: ids, uncertain: !refused)
            if reviews.isEmpty || !refused {
                holdNextSend(owner.id, after: error, refused: refused)
            } else if state.sessions.first(where: { $0.id == owner.id })?.activeTurn == turn {
                // Keep refused review feedback queued for an idle turn. This also
                // covers providers that reject steering of the current turn.
                reviewFeedbackRefusedTurn[owner.id] = turn
            }
            wakeInbox(owner.id)
            try? persist(refused ? "goal.feedback_not_sent" : "goal.feedback_uncertain")
        }
    }
    func activateGoalForFeedback(_ id: String, userFeedbackAt: Date?) {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), state.goals?[i].automaticOwner == true else { return }
        state.goals?[i].workState = "agent"
        if let userFeedbackAt, userFeedbackAt > (state.goals?[i].lastUserFeedbackAt ?? .distantPast) {
            state.goals?[i].lastUserFeedbackAt = userFeedbackAt
            state.goals?[i].repairRequested = false
        }
    }
    public func goalCanvasSessions(_ id: String, includeArchived: Bool = false) -> [Session] { view.goalCanvasSessions(id, includeArchived: includeArchived) }
}

extension WorkspaceView {
    public func goalWorkState(_ goal: Goal) -> GoalWorkState {
        GoalWorkState(rawValue: goal.workState ?? "agent") ?? .agent
    }
    public func goalOwner(_ goal: Goal) -> Session? {
        // The owner is the session with the goal's manager ID, if it qualifies.
        guard let session = session(goal.managerID), isGoalOwner(session, of: goal) else { return nil }
        return session
    }
    /// The last lead remains visible on its finished goal. It has no live
    /// ownership or dispatch rights until Reopen restores its binding.
    func displayedLead(_ goal: Goal) -> Session? {
        if goal.status == "done", let lead = session(goal.managerID), lead.coordinatorGoalID == goal.id,
           !lead.isHistoryOnly, lead.coordinatorGeneration == goal.coordinatorGeneration { return lead }
        return goalOwner(goal)
    }
    public func goalCanvasSessions(_ id: String, includeArchived: Bool = false) -> [Session] {
        guard let goal = indexedGoal(id) else { return [] }
        let positions = caches.sessionPositions(state.sessions)
        let finishedLead = goal.status == "done" ? displayedLead(goal)?.id : nil
        var seen = Set<String>()
        var matched: [(Int, Session)] = []
        for member in goalFamily(goal) {
            for session in goalAssociatedSessions(member) {
                guard (includeArchived || !session.archived || session.id == finishedLead), seen.insert(session.id).inserted else { continue }
                matched.append((positions[session.id] ?? Int.max, session))
            }
        }
        if matched.count > 1 {
            let ownerID = goal.managerID
            matched.sort { lhs, rhs in
                let leftIsOwner = lhs.1.id == ownerID
                let rightIsOwner = rhs.1.id == ownerID
                if leftIsOwner != rightIsOwner { return leftIsOwner }
                return lhs.0 < rhs.0
            }
        }
        return matched.map(\.1)
    }
}

extension WorkspaceView {
    /// `goalOwner`'s test for one session, for callers that look sessions up by ID.
    func isGoalOwner(_ session: Session, of goal: Goal) -> Bool {
        session.id == goal.managerID && session.coordinatorGoalID == goal.id &&
            session.coordinatorGeneration == goal.coordinatorGeneration && !session.archived && ownerMatchesGoalProject(session, goal)
    }
}
