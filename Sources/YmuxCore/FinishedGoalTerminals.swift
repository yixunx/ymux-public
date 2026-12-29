import Foundation

/// A finished goal's agents don't keep terminals running (#158). Each embedded
/// terminal is a live CLI process, and for Claude that process is the agent
/// itself. Marking a goal done closes the terminals of its settled agents (busy
/// ones once they settle), launch skips starting Claude for them, and nothing
/// attaches until the goal is reopened or the user presses Attach. Conversations
/// are kept; work sent to such an agent starts its process again on demand.
/// After a restart the same holds (#210): launch and reconciliation leave these
/// agents alone, and a Codex thread is resumed only when work is sent to it,
/// because each loaded thread runs its own MCP servers.
///
/// Closing a Codex terminal doesn't unload its thread: ymux's own connection stays
/// subscribed, so the thread and its MCP servers would stay up until the host
/// restarts (#235). `unloadThread` unsubscribes; Codex unloads a thread about a
/// minute after its last subscriber leaves, and its MCP servers exit with it. No
/// session keeps a thread it isn't using: this covers finished goals, archived
/// agents and conversations a session has replaced.
extension Coordinator {
    public func goalID(of session: Session) -> String? { view.goalID(of: session) }
    public func isOnFinishedGoal(_ session: Session) -> Bool { view.isOnFinishedGoal(session) }
    public func overviewSessions(includeArchived: Bool = false, includeFinished: Bool = false) -> [Session] { view.overviewSessions(includeArchived: includeArchived, includeFinished: includeFinished) }
    func waitsForFinishedGoal(_ s: Session) -> Bool { view.waitsForFinishedGoal(s) }
    func finishedGoalTerminalIsSettled(_ s: Session) -> Bool {
        s.activity == "Idle" && s.activeTurn == nil && !inFlight.contains(s.id) && !switchingModels.contains(s.id)
            && !isHeldUp(s.id) && !backgroundWorkKeepsRunning(s.id)
    }
    /// Queues the goal's agents for closing; called when the goal is marked done.
    func parkTerminals(ofGoal goalID: String) {
        let family = Set([goalID] + (state.goals ?? []).filter { goalAncestors($0.id)?.contains(where: { $0.id == goalID }) == true }.map(\.id))
        for s in state.sessions where !s.archived && self.goalID(of: s).map(family.contains) == true { pendingTerminalParking.insert(s.id) }
        parkSettledTerminals()
    }
    /// Closes queued terminals whose agents have settled. Reopening the goal, or a
    /// session that went away, drops it from the queue.
    func parkSettledTerminals() {
        stopGoalAgents()
        for id in pendingTerminalParking {
            guard let s = state.sessions.first(where: { $0.id == id }), !s.archived, isOnFinishedGoal(s) else { pendingTerminalParking.remove(id); continue }
            guard finishedGoalTerminalIsSettled(s) else { continue }
            pendingTerminalParking.remove(id)
            if embeddedAttachments.contains(id) || claudeReady.contains(id) {
                // Claude's exit is expected here: keep the agent Idle so reopening can send it work.
                parkingTerminals.insert(id)
                terminals?.stop(id)
                parkingTerminals.remove(id)
            }
            unloadThread(of: s)
        }
    }
    /// Lets Codex unload a settled session's thread. The conversation stays on disk:
    /// work sent to the session, or a terminal attaching, resumes it first.
    func unloadThread(of session: Session) {
        if session.provider == .agy {
            closeAgyACP(session.id, preserveFeed: true)
            return
        }
        guard session.provider == .codex, !deferredThreads.contains(session.id), client.connected,
              !externalTerminalIsOpen(session.id), session.terminalPID == nil, let task = releaseThread(session.threadID) else { return }
        deferredThreads.insert(session.id)
        unloadingThreads[session.id] = task
        Task { [weak self, id = session.id] in
            await task.value
            if self?.unloadingThreads[id] == task { self?.unloadingThreads[id] = nil }
        }
    }
    /// Unsubscribes ymux's connection from a thread nothing uses any more. A failure
    /// only leaves the thread loaded until the host restarts.
    @discardableResult func releaseThread(_ threadID: String) -> Task<Void, Never>? {
        endAskedCatchUp(thread: threadID)
        guard !threadID.isEmpty, client.connected else { return nil }
        return Task { [client] in _ = try? await client.call("thread/unsubscribe", ["threadId": threadID]) }
    }
}

extension WorkspaceView {
    /// The goal a lead, worker or side chat works on.
    public func goalID(of session: Session) -> String? { session.coordinatorGoalID ?? session.goalID ?? session.sideChatGoalID }
    /// True when the session's goal (or an ancestor) is done.
    public func isOnFinishedGoal(_ session: Session) -> Bool {
        guard let id = goalID(of: session), let goal = state.goals?.first(where: { $0.id == id }) else { return false }
        return goal.status == "done" || goalAncestors(id)?.contains(where: { $0.status == "done" }) == true
    }
    /// Whether showing this agent attaches its terminal by itself. A finished goal's
    /// agents stay detached until the goal is reopened or the user presses Attach
    /// (#158), on this Mac and on a remote host (#277), where attaching starts the
    /// agent's process (Claude Code, or Codex's TUI) on the host.
    /// Nor does showing a hibernated agent start it (#390): its work does, or Resume.
    public func attachesTerminalWhenShown(_ session: Session) -> Bool { !session.archived && !isOnFinishedGoal(session) && !session.isHibernated && !lostConversationIDs.contains(session.id) }
    /// Overview's agents (#232): live sessions other than side chats and saved
    /// history. Archived agents and agents of finished goals appear only on request,
    /// so the board doesn't grow with every goal you finish.
    public func overviewSessions(includeArchived: Bool = false, includeFinished: Bool = false) -> [Session] {
        let finished = includeFinished ? [] : Set((state.goals ?? []).filter {
            $0.status == "done" || goalAncestors($0.id)?.contains(where: { $0.status == "done" }) == true
        }.map(\.id))
        return state.sessions.filter {
            (includeArchived || !$0.archived) && !$0.isHistoryOnly && !$0.isSideChat && goalID(of: $0).map(finished.contains) != true
        }
    }
    /// A settled agent of a finished goal: launch doesn't start its Claude process
    /// or resume its Codex thread, and reconciliation skips it (#158, #210).
    func waitsForFinishedGoal(_ s: Session) -> Bool { s.activeTurn == nil && isOnFinishedGoal(s) }
}
