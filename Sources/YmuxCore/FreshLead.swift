import Foundation

/// How large an agent's conversation is (#314): the tokens its model read on its latest call.
/// Claude: the latest assistant message's usage in Claude Code's transcript (`input_tokens +
/// cache_read_input_tokens + cache_creation_input_tokens`). Codex: `last.inputTokens` of
/// `thread/tokenUsage/updated`, which includes cached input.
public struct ContextUsage: Codable, Equatable, Sendable {
    /// The conversation it was measured in: another one (`/clear`, a model change) starts unmeasured.
    public var threadID: String
    public var tokens: Int
    public var measuredAt: Date
    public init(threadID: String, tokens: Int, measuredAt: Date = Date()) { self.threadID = threadID; self.tokens = tokens; self.measuredAt = measuredAt }
    /// "850", "214k", "1.2M".
    public static func label(_ tokens: Int) -> String {
        if tokens < 1000 { return String(tokens) }
        let thousands = Int((Double(tokens) / 1000).rounded())
        if thousands < 1000 { return "\(thousands)k" }
        let millions = (Double(tokens) / 100_000).rounded() / 10
        return (millions == millions.rounded() ? String(Int(millions)) : String(millions)) + "M"
    }
}

extension Session {
    /// The current conversation's context in tokens (#314); nil until it's measured, and after compaction.
    public var contextTokens: Int? { context?.threadID == threadID ? context?.tokens : nil }
}

extension Goal {
    /// A fresh lead starts at about 50–60k tokens, so a lead above this has gathered a lot since.
    public static let freshLeadDefaultThreshold = 200_000
    /// What `ymux_update_goal` accepts: near a fresh lead's own size, every idle would replace it.
    static let freshLeadThresholdRange = 100_000...2_000_000

    static func validatedFreshLeadThreshold(_ value: Any) throws -> Int {
        guard let tokens = value as? Int, freshLeadThresholdRange.contains(tokens) else {
            throw YmuxError.message("fresh_lead_threshold is a number of tokens from \(freshLeadThresholdRange.lowerBound) to \(freshLeadThresholdRange.upperBound)")
        }
        return tokens
    }
}

extension WorkspaceView {
    /// Whether ymux starts a fresh lead when the goal goes idle with a large context (#314):
    /// the goal's setting, or by default whether it runs in the background.
    public func startsFreshLead(_ goal: Goal) -> Bool { goal.freshLead ?? goalRunsInBackground(goal) }
    public func freshLeadThreshold(_ goal: Goal) -> Int { goal.freshLeadThreshold ?? Goal.freshLeadDefaultThreshold }
    /// The goal's earlier leads: archived conversations that led it before the current one
    /// (#152, #314), which the goal's canvas shows with its archived agents.
    public func formerLeads(_ goalID: String) -> [Session] {
        guard let goal = state.goals?.first(where: { $0.id == goalID }) else { return [] }
        return state.sessions.filter { $0.coordinatorGoalID == goalID && $0.archived && !$0.isHistoryOnly && $0.id != goal.managerID }
    }
}

/// What the tail of a Claude Code transcript says about the conversation's size.
enum ClaudeContextReading: Equatable { case tokens(Int), compacted }

@MainActor extension Coordinator {
    /// How long a lead stays quiet after its turn before it can be replaced (#314): Claude Code
    /// can start another turn by itself right after one ends (a queued message, the Stop hook).
    nonisolated static let freshLeadQuietPeriod: TimeInterval = 10

    public func setBackgroundFreshLeadThreshold(_ tokens: Int) throws {
        let before = state
        state.settings.backgroundFreshLeadThreshold = try Goal.validatedFreshLeadThreshold(tokens)
        do { try persist("settings.background_fresh_lead_threshold") } catch { state = before; throw error }
    }

    public var canSetGoalFreshLead: Bool { true }
    public var canSetGoalFreshLeadThreshold: Bool { true }

    /// Each menu action changes only the field the user picked. In particular, editing a
    /// threshold must not pin the default on/off choice to today's background status.
    public func setGoalFreshLead(_ id: String, _ on: Bool?, threshold: Int?) throws {
        guard let goal = view.goal(id) else { throw YmuxError.message("Unknown goal") }
        try ensureGoalNotMoving(id)
        guard goal.automaticOwner == true else { throw YmuxError.message("Only a goal with its own lead agent can get a fresh lead") }
        guard on != nil || threshold != nil else { throw YmuxError.message("Choose a fresh lead setting or threshold") }
        var changed = goal
        if let on { changed.freshLead = on }
        if let threshold { changed.freshLeadThreshold = try Goal.validatedFreshLeadThreshold(threshold) }
        guard changed.freshLead != goal.freshLead || changed.freshLeadThreshold != goal.freshLeadThreshold else { return }
        try saveFreshLeadSettings(changed)
    }

    /// A manager changing a delegated goal's settings must leave its lead's inbox and events alone.
    func saveFreshLeadSettings(_ changed: Goal) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == changed.id }) else { throw YmuxError.message("Unknown goal") }
        let before = state
        state.goals?[i] = changed
        do { try persist("goal.fresh_lead_changed") } catch { state = before; throw error }
    }

    // MARK: Measuring

    /// Saves a session's context size; nil when it's unknown again (after compaction).
    func setContext(_ index: Int, tokens: Int?) {
        let s = state.sessions[index]
        let usage = tokens.map { ContextUsage(threadID: s.threadID, tokens: $0) }
        guard s.context?.threadID != usage?.threadID || s.context?.tokens != usage?.tokens else { return }
        state.sessions[index].context = usage
        saveUI()
    }
    /// `thread/tokenUsage/updated` (Codex, #314) arrives after each model call. While the turn
    /// runs it's kept aside and saved when the turn ends, so the window doesn't redraw for each.
    func noteCodexTokenUsage(_ index: Int, _ params: Object) {
        guard let tokens = Self.codexContextTokens(params) else { return }
        let s = state.sessions[index]
        if s.activeTurn != nil { contextDuringTurn[s.id] = ContextUsage(threadID: s.threadID, tokens: tokens) }
        else { setContext(index, tokens: tokens) }
    }
    /// The size kept aside during the turn that just ended, if it's this conversation's.
    func saveContextOfEndedTurn(_ index: Int) {
        guard let usage = contextDuringTurn.removeValue(forKey: state.sessions[index].id), usage.threadID == state.sessions[index].threadID else { return }
        state.sessions[index].context = usage
    }
    /// Compaction makes the last size wrong until the next model call measures it again.
    func forgetContext(_ index: Int) {
        contextDuringTurn[state.sessions[index].id] = nil
        if state.sessions[index].context != nil { state.sessions[index].context = nil }
    }
    nonisolated static func codexContextTokens(_ params: Object) -> Int? {
        let value = object(object(params["tokenUsage"])["last"])["inputTokens"]
        if let tokens = value as? Int { return tokens }
        return (value as? Double).map { Int($0) }
    }
    /// Reads a Claude session's context size from Claude Code's transcript, after its turn (#314),
    /// off the main actor. The read doesn't keep the coordinator (and its data folder's lock).
    @discardableResult func measureClaudeContext(_ id: String) -> Task<Void, Never>? {
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider == .claude, !s.threadID.isEmpty else { return nil }
        let thread = s.threadID, workspace = s.workspace, projects = claudeProjectsDirectory
        return Task.detached(priority: .utility) { [weak self] in
            guard let reading = Self.claudeTranscriptURL(threadID: thread, workspace: workspace, projects: projects).flatMap({ Self.claudeContext(transcript: $0) }) else { return }
            await self?.saveClaudeContext(id, thread: thread, reading)
        }
    }
    private func saveClaudeContext(_ id: String, thread: String, _ reading: ClaudeContextReading) {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[i].threadID == thread else { return }
        switch reading {
        case .tokens(let tokens): setContext(i, tokens: tokens)
        case .compacted: setContext(i, tokens: nil)
        }
    }
    /// Claude Code keeps a conversation in `<projects>/<its folder name for the cwd>/<thread>.jsonl`.
    nonisolated static func claudeTranscriptURL(threadID: String, workspace: String, projects: URL) -> URL? {
        for path in [workspace, URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path] {
            let url = projects.appendingPathComponent(GoalMovePackage.claudeFolderName(path)).appendingPathComponent(threadID + ".jsonl")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return GoalMovePackage.claudeTranscript(threadID, in: projects)
    }
    /// Reads the transcript from its end: a long conversation's transcript has tens of megabytes.
    nonisolated static func claudeContext(transcript url: URL) -> ClaudeContextReading? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        for window in [UInt64(1 << 20), UInt64(16 << 20)] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
            if let reading = claudeContextReading(data, complete: start == 0) { return reading }
            if start == 0 { return nil }
        }
        return nil
    }
    /// The size in a transcript's tail: the usage of its latest main-conversation assistant
    /// message, or `compacted` when the conversation compacted after it. `complete`: the tail
    /// starts at the file's beginning, so its first line is whole.
    nonisolated static func claudeContextReading(_ tail: Data, complete: Bool) -> ClaudeContextReading? {
        var lines = tail.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        if !complete, !lines.isEmpty { lines.removeFirst() }
        let usageKey = Data("\"usage\"".utf8), boundaryKey = Data("compact_boundary".utf8)
        for line in lines.reversed() {
            let usage = line.range(of: usageKey) != nil, boundary = line.range(of: boundaryKey) != nil
            guard usage || boundary, let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? Object else { continue }
            if ClaudeCompactionBoundary.isMainBoundary(entry) { return .compacted }
            guard string(entry["type"]) == "assistant", entry["isSidechain"] as? Bool != true else { continue }
            let message = object(entry["message"])
            guard string(message["model"]) != "<synthetic>", let counts = message["usage"] as? Object else { continue }
            func count(_ key: String) -> Int { (counts[key] as? Int) ?? (counts[key] as? Double).map { Int($0) } ?? 0 }
            let tokens = count("input_tokens") + count("cache_read_input_tokens") + count("cache_creation_input_tokens")
            if tokens > 0 { return .tokens(tokens) }
        }
        return nil
    }

    // MARK: Replacing

    /// Starts a fresh lead for each goal whose lead went idle above its threshold (#314);
    /// `maintenanceTick` calls it. Returns the goals whose lead it's replacing.
    @discardableResult func startFreshLeadsWhenIdle(now: Date = Date()) -> [String] {
        var replacing: [String] = []
        for goal in state.goals ?? [] where goal.status == "active" && goal.automaticOwner == true && goal.ownerReplacementGeneration == nil {
            guard let reason = freshLeadReason(goal, now: now) else { continue }
            do { try requestFreshLead(goal.id, reason: reason); replacing.append(goal.id) }
            catch { setGoalOwnerError(goal.id, error.localizedDescription) }
        }
        return replacing
    }
    /// Why the goal's lead should make way for a fresh one now ("context 640k at idle"), or nil.
    /// All of these hold:
    /// - the goal's setting is on, and the lead's last measured context is above its threshold;
    /// - the lead's last turn completed at least `freshLeadQuietPeriod` ago and nothing of it is
    ///   still going: no tool call, inbox wait, Claude background task or queued message, request
    ///   for the user, model change or review being sent;
    /// - nothing is on its way to it: no update for the goal pending or unconfirmed, no inbox
    ///   message to it pending, and no agent of the goal or report of the lead at work (`goalIsBusy`);
    /// - the goal waits on a check or the user, or it runs in the background with nothing to do;
    /// - its provider can start the new lead now.
    /// A replacement asked for clears the lead (`goalOwner` is nil until the new one is bound),
    /// and the new lead has no measured context until its first turn, so one idle period never
    /// replaces twice.
    func freshLeadReason(_ goal: Goal, now: Date = Date()) -> String? {
        guard goal.automaticOwner == true, goal.ownerReplacementGeneration == nil, goalIsEffectivelyActive(goal), view.startsFreshLead(goal),
              let owner = goalOwner(goal), let tokens = owner.contextTokens, tokens > view.freshLeadThreshold(goal) else { return nil }
        guard owner.reportedTurnStatus == "completed", now.timeIntervalSince(owner.updatedAt) >= Self.freshLeadQuietPeriod, goalOwnerHasSettled(owner),
              // Its questions would go with it.
              !attention.contains(where: { $0.sessionID == owner.id }), !owner.hasOpenAskedQuestions, !mayHaveAskedMore(owner),
              !waitingSessionIDs.contains(owner.id), claudeQueued[owner.id] == nil, (executingTools[owner.id] ?? 0) == 0,
              !switchingModels.contains(owner.id), !sendingReviewsTo.contains(owner.id), !provisioningGoals.contains(goal.id), goalWorkTasks[goal.id] == nil else { return nil }
        guard goal.reviewState == "none", !(state.supervisorUpdates ?? []).contains(where: { $0.managerID == owner.id && ["pending", "sending"].contains($0.delivery) }),
              !view.goalIsBusy(goal), !state.sessions.contains(where: { $0.parentID == owner.id && reportIsAtWork($0) }) else { return nil }
        guard goalWorkState(goal) != .agent || goalRunsInBackground(goal) else { return nil }
        guard canStartWork(provider: owner.provider), providerProblem(owner.provider) == nil else { return nil }
        return "context \(ContextUsage.label(tokens)) at idle"
    }
    private func reportIsAtWork(_ s: Session) -> Bool {
        !s.archived && !s.isHistoryOnly && (s.activeTurn != nil || s.activity == "Running" || inFlight.contains(s.id) || waitingSessionIDs.contains(s.id)
            || hasBackgroundWork(s) || isHeldUp(s.id))
    }
    /// The same handover as a manager's `replaceGoalOwner` (#152), with ymux's reason, which
    /// the old lead keeps (`Session.replacedReason`). Nothing is posted to the discussion.
    func requestFreshLead(_ id: String, reason: String) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), let goal = state.goals?[i], let owner = goalOwner(goal) else { return }
        let before = state
        markForFreshLead(i, owner: owner, reason: reason)
        do { try persist("goal.fresh_lead_requested") } catch { state = before; throw error }
        scheduleGoalWork(id)
    }

    func markForFreshLead(_ i: Int, owner: Session, reason: String) {
        state.goals?[i].ownerReplacementGeneration = owner.coordinatorGeneration
        state.goals?[i].ownerReplacementModelChoice = nil
        state.goals?[i].ownerReplacementReason = reason
        state.goals?[i].revision += 1
    }
}
