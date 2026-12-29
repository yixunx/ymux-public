import Foundation

/// What quitting the Mac app asks and does (#311). Claude Code sessions are interrupted
/// through their terminals, whether or not Codex is connected; Codex sessions only while
/// Codex is connected. When Codex is disconnected the question says which sessions can't
/// be interrupted, and the quit doesn't fail on them later (`interruptForQuit`'s
/// `skippingDisconnectedCodex`). A restart from the phone (#289) asks nothing on the Mac and
/// interrupts as `interrupt` says.
///
/// Only this Mac's sessions count (#328). A remote host's agents aren't in this Mac's state:
/// quitting closes the connection to its `ymuxd`, which keeps running them, so with remote
/// hosts set up the question says so. Sessions here doing a step a remote goal asked this Mac
/// for (a local task, #313) are this Mac's and stop with it; the question names them.
public struct QuitPlan: Equatable, Sendable {
    public struct Question: Equatable, Sendable {
        public var title: String
        public var text: String
        /// The button that quits; the other one is "Keep running".
        public var confirm: String
    }
    /// Nil when nothing is working: the app quits without asking.
    public var question: Question?
    /// Whether the quit interrupts open turns before it records the quit.
    public var interrupt: Bool

    /// - Parameters:
    ///   - working: the provider of each session doing real work (`sessionsWorkingForQuit`).
    ///   - open: the provider of each session with an open turn, including ones only waiting
    ///     for messages, which don't ask but are still interrupted.
    ///   - forRemoteGoals: how many of `working` do local tasks for remote goals.
    ///   - subagentsOnly: how many of `working` have ended their own turn but not a Codex subagent's (#462).
    ///   - remoteHosts: whether any remote host is set up.
    public init(working: [AgentProvider], open: [AgentProvider], codexConnected: Bool, forRemoteGoals: Int = 0, subagentsOnly: Int = 0, remoteHosts: Bool = false) {
        interrupt = open.contains(where: { $0 != .codex }) || (codexConnected && open.contains(.codex))
        let total = working.count, codex = working.filter { $0 == .codex }.count, claude = working.filter { $0 == .claude }.count, pi = working.filter { $0 == .pi }.count
        guard total > 0 else { question = nil; return }
        var notes = ""
        let tasks = min(forRemoteGoals, total)
        if tasks > 0 {
            let subject = total == 1 ? "It is" : tasks == total ? (total == 2 ? "Both are" : "All \(total) are") : "\(tasks) of them \(tasks == 1 ? "is" : "are")"
            notes += " \(subject) doing \(tasks == 1 ? "a step that a remote goal" : "steps that remote goals") asked this Mac for; quitting stops \(tasks == 1 ? "that step" : "them") too, and \(tasks == 1 ? "its goal waits" : "their goals wait") for the result."
        }
        if subagentsOnly > 0 {
            notes += total == 1 ? " Its own turn has ended, but a subagent it started is still running."
                : " \(min(subagentsOnly, total)) of them \(subagentsOnly == 1 ? "has" : "have") ended \(subagentsOnly == 1 ? "its own turn, but a subagent it started is" : "their own turns, but subagents they started are") still running."
        }
        if remoteHosts { notes += " Goals on remote hosts aren't affected: their agents keep running there." }
        let service = "You can still quit: ymux will close its terminals and try to stop its verified Codex service; work may continue if it can't be stopped. Reconnect and inspect the sessions before sending more work."
        if codexConnected || codex == 0 {
            question = Question(title: "\(Self.sessions(total)) on this Mac \(total == 1 ? "is" : "are") still working",
                                text: "Keep ymux open, or interrupt \(total == 1 ? "it" : "them") and quit. Conversations remain resumable." + notes,
                                confirm: "Interrupt and quit")
        } else if codex == total {
            question = Question(title: "\(Self.sessions(total)) on this Mac may still be working",
                                text: "Codex is disconnected, so ymux can't interrupt \(total == 1 ? "this session or confirm it stops" : "these sessions or confirm they stop"). \(service)" + notes,
                                confirm: "Quit anyway")
        } else {
            let terminalSessions = working.contains(.agy) ? "the non-Codex sessions" : pi > 0
                ? (claude > 0 ? "the \(claude) Claude Code and \(pi) Pi sessions" : pi == 1 ? "the Pi session" : "the \(pi) Pi sessions")
                : (claude == 1 ? "the Claude Code session" : "the \(claude) Claude Code sessions")
            question = Question(title: "\(Self.sessions(total)) on this Mac may still be working",
                                text: "ymux will interrupt \(terminalSessions). Codex is disconnected, so it can't interrupt \(codex == 1 ? "the Codex session or confirm it stops" : "the \(codex) Codex sessions or confirm they stop"). \(service)" + notes,
                                confirm: "Interrupt and quit")
        }
    }

    static func sessions(_ n: Int) -> String { n == 1 ? "1 session" : "\(n) sessions" }
}

extension Coordinator {
    /// The quit question and whether to interrupt, for this coordinator's sessions now.
    public var quitPlan: QuitPlan {
        let working = sessionsWorkingForQuit, subagents = sessionsRunningSubagents
        return QuitPlan(working: working.map(\.provider),
                        open: state.sessions.filter { $0.activeTurn != nil || subagents.contains($0.id) }.map(\.provider),
                        codexConnected: client.connected,
                        forRemoteGoals: working.filter(doesLocalTaskForRemoteGoal).count,
                        subagentsOnly: working.filter { $0.activeTurn == nil }.count,
                        remoteHosts: !(state.settings.remoteHosts ?? []).isEmpty)
    }
    /// Whether this Mac's session works in a local goal, or its subgoal, that a remote goal
    /// asked for (`Goal.localTaskFor`, docs/local-tasks.md).
    func doesLocalTaskForRemoteGoal(_ session: Session) -> Bool {
        guard let id = goalID(of: session), let goal = state.goals?.first(where: { $0.id == id }) else { return false }
        return goal.localTaskFor != nil || (view.goalAncestors(id) ?? []).contains { $0.localTaskFor != nil }
    }
}
