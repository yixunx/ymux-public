import Foundation
import YmuxProtocol

/// How the app restarts itself (#289). The Mac app supplies one (`AppRestart` in YmuxApp):
/// it quits through the app's normal quit and relaunches the bundle at its installed path.
/// ymuxd and the probes have none, so their hosts don't list `host.restart`.
@MainActor public protocol HostRestarter: AnyObject {
    /// The running version and, when an install replaced the bundle, the installed one.
    var versions: (running: String, installed: String?) { get }
    /// Why the app can't restart now, or nil.
    var blocker: String? { get }
    /// Starts the restart. It must not quit before the caller's answer is on its way: the
    /// app quits a moment later. `source` names who asked, for the restart log. Throws when
    /// the restart can't start; nothing has changed then.
    func restart(source: String) throws
}

extension Coordinator {
    /// The agents quitting interrupts (#289): turns in progress, except ones only waiting for
    /// messages (`sessionsWorkingForQuit`, the Mac's quit question), and background
    /// tasks in Claude Code and Antigravity, which end with the app's terminals.
    public var agentsInterruptedByQuit: [Session] {
        let working = Set(sessionsWorkingForQuit.map(\.id))
        return state.sessions.filter { !$0.archived && !$0.isHistoryOnly && (working.contains($0.id) || view.hasBackgroundWork($0)) }
    }
}

extension HostService {
    /// `host.restartInfo`: the versions, the agents a restart would interrupt, and anything
    /// that stops it.
    func restartInfo() throws -> HostAPI.RestartInfo {
        guard let restarter else { throw HostAPI.Failure(.rejected, Self.cannotRestart) }
        let view = model.view
        let sessions = model.agentsInterruptedByQuit
        let agents = sessions.map { s in
            HostAPI.RunningAgent(sessionID: s.id, title: s.title, role: restartRole(s),
                                 activity: s.activeTurn == nil && model.sessionsRunningSubagents.contains(s.id) ? "Subagent running" : view.runningAgentActivity(s))
        }
        // As the Mac's quit says: without Codex, interrupting its agents can't be confirmed.
        let unconfirmed = !model.client.connected && sessions.contains { $0.provider == .codex && $0.activeTurn != nil }
        let versions = restarter.versions
        return HostAPI.RestartInfo(running: versions.running, installed: versions.installed, agents: agents,
                                   warning: unconfirmed ? "Codex is disconnected, so ymux can't confirm its agents stop. Their work may go on after the restart; check them before sending more." : nil,
                                   blocker: restarter.blocker)
    }

    /// `host.restart`. A request for an earlier instance of the app is a restart that
    /// already happened: `restarted`, duplicate, and nothing more.
    func restart(_ p: HostAPI.Restart, caller: HostCaller) throws -> HostAPI.CommandResult {
        guard let restarter else { throw HostAPI.Failure(.rejected, Self.cannotRestart) }
        guard p.instanceID == instanceID else { return HostAPI.CommandResult(outcome: "restarted", duplicate: true) }
        guard UUID(uuidString: p.requestID) != nil else { throw HostAPI.Failure(.badRequest, "requestID must be a UUID") }
        if let blocker = restarter.blocker { throw HostAPI.Failure(.rejected, blocker) }
        try restarter.restart(source: caller.identity ?? caller.transport)
        return HostAPI.CommandResult(outcome: "restarting", duplicate: false)
    }

    static let cannotRestart = "This host can't restart itself from a client"

    /// The agent's place, in the restart question: the goal manager, a goal's lead, or an
    /// agent working on a goal.
    func restartRole(_ s: Session) -> String {
        let goals = model.state.goals ?? []
        func title(_ id: String?) -> String? { id.flatMap { id in goals.first { $0.id == id }?.title } }
        if s.isGoalManager { return "Goal manager" }
        if let goal = title(s.coordinatorGoalID) { return "Lead of “\(goal)”" }
        if let goal = title(s.sideChatGoalID) { return "Side chat on “\(goal)”" }
        if let goal = title(s.goalID) { return "Worker on “\(goal)”" }
        return s.manager ? "Manager" : "Agent"
    }
}
