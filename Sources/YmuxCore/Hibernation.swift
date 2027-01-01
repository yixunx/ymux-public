import Foundation

/// Why an idle agent keeps its process (#390). Anything ymux doesn't know counts as a reason.
public struct HibernationBlocker: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        // Never in scope, or not now.
        case turnedOff, otherHost, notLive, role, goal, notWaiting, waitsForUser, localTask, moving, replacingLead
        // What it's doing.
        case notConnected, oldPlugin, notIdle, noTurnYet, turnNotCompleted, ownWork, workUnknown, modeUnknown, modeDiffers
        case question, dispatching, waiting, tools, commands, externalTerminal, restoring, undelivered
        // Restart lead or the watchdog.
        case restarting
        // When.
        case noNextCheck, checkSoon, checkFar, recentlyActive, viewed, typed
        // Read from its files, and asked of it last.
        case turnNotRecorded, transcript, busy, draft, compacting, queued, connectedElsewhere, stopping
    }
    public var kind: Kind
    /// For people and agents; no conversation text.
    public var reason: String
    init(_ kind: Kind, _ reason: String) { self.kind = kind; self.reason = reason }
}

/// Everything the decision to hibernate an agent rests on, as it is at one moment. The cheap
/// part: `HibernationPolicy` also needs what's on disk and the plugin's own answer.
struct HibernationFacts: Equatable {
    enum Role: Equatable { case lead, worker, manager, other(String) }
    struct GoalFacts: Equatable {
        /// `active` or `snoozed` (until `snoozedUntil`) by itself, with every goal above it active.
        var status: String
        var snoozedUntil: Date?
        var background: Bool
        var workState: GoalWorkState
        /// An agent of the goal or its subgoals asks the user something in its terminal (a question
        /// or an approval). An open action for the user doesn't count: a lead waiting for the user's
        /// answer may hibernate (#390 phase a), and the answer wakes it.
        var asking: Bool
        /// The goal does a remote goal's local task, or waits for one.
        var localTask: Bool
        var replacingLead: Bool
        var nextCheck: Date?
    }
    var now: Date
    /// The setting; the user's Hibernate Now needs it too.
    var turnedOn: Bool
    var thisHostHibernates: Bool
    var provider: AgentProvider
    /// Not archived, not saved history, and with a conversation.
    var live: Bool
    var role: Role
    var goal: GoalFacts?
    var moving: Bool
    /// Connected, with a heartbeat in the last 10 s.
    var connected: Bool
    /// Its plugin can answer `quiesce`.
    var canHold: Bool
    /// Its turn is over and the next one isn't starting.
    var idle: Bool
    /// How its last turn ended, as Claude Code reported it.
    enum LastTurn: Equatable {
        /// It hasn't taken one: a new lead, say, started with `--session-id`.
        case none
        case completed
        /// Claude Code ended it with an error or a refusal; its history says which (#390).
        case failed
        /// Interrupted, or not known to have ended.
        case unfinished
    }
    var lastTurn: LastTurn
    var work: ClaudeSessionWork
    /// Its plugin can ask Claude Code for its schedules (CronList) just before the stop.
    var canListSchedules = false
    var permissionMode: KnownPermissionMode
    var question: Bool
    /// Something is being sent to it, or about to be.
    var dispatching: Bool
    var waitingForInbox: Bool
    var toolsRunning: Bool
    var commandsPending: Bool
    var externalTerminal: Bool
    var restoring: Bool
    var undelivered: Bool
    /// It's being restarted (Restart lead).
    var restarting = false
    /// A message Claude Code queued and hasn't delivered.
    var queued: Bool
    /// The latest of its turns, messages to it, its process's start and input.
    var lastUsed: Date
    /// When its terminal was last shown.
    var lastViewed: Date?
    var lastActive: Date { max(lastUsed, lastViewed ?? .distantPast) }
    /// Input to this process's terminal, and when the latest turn started (nil: not in this process).
    var lastInput: Date?
    var lastTurnStart: Date?
    var viewed: Bool
}

/// The permission mode to hibernate with.
enum KnownPermissionMode: Equatable {
    case known(String)
    case unknown
    /// Two sources don't agree.
    case differs
    /// `Stop` didn't say; the conversation's history is read before the stop.
    case toRead

    /// The mode from both sources (#390): `Stop`'s report, kept while nothing can have changed it,
    /// and the last mode in the history, unless a tool after it may have changed it. When both
    /// are there they must agree.
    static func combine(stop: String?, history: ClaudeModeHistory.Reading?) -> KnownPermissionMode {
        let written = history.flatMap { $0.changing ? nil : $0.mode }
        switch (stop, written) {
        case (let stop?, let written?): return stop == written ? .known(stop) : .differs
        case (let stop?, nil): return .known(stop)
        case (nil, let written?): return .known(written)
        case (nil, nil): return .unknown
        }
    }
}

enum HibernationPolicy {
    static let idleTime: TimeInterval = 15 * 60
    /// What Hibernate Now waits for instead: Claude Code can still start a turn right after one.
    static let manualIdleTime: TimeInterval = 10
    static let soonestCheck: TimeInterval = 5 * 60
    /// Claude Code deletes conversations not written for 30 days (`cleanupPeriodDays`).
    static let latestCheck: TimeInterval = 14 * 86400
    /// How long one is hibernated before it's resumed once, which writes its conversation's file.
    static let keepAlive: TimeInterval = 14 * 86400
    /// The modes Claude Code 2.1.332 comes back in with `--resume` unchanged or stricter, with
    /// `--permission-mode` for `default` and `plan` (`ClaudePermissionMode.restorable`), and for
    /// `auto` when waking a hibernated agent: measured, auto turned off meanwhile gives `default`,
    /// a stricter `defaultMode` meanwhile keeps `auto`; left out, it would take the settings' mode.
    static let modes: Set<String> = ["default", "plan", "acceptEdits", "dontAsk", "bypassPermissions", "auto"]
    static func modeBlocker(_ mode: KnownPermissionMode) -> HibernationBlocker? {
        switch mode {
        case .known(let mode): return modes.contains(mode) ? nil : HibernationBlocker(.modeUnknown, "Its permission mode may not come back after a resume.")
        case .unknown: return HibernationBlocker(.modeUnknown, "Its permission mode isn't known, so a resume could be more permissive.")
        case .differs: return HibernationBlocker(.modeDiffers, "What's known of its permission mode doesn't agree.")
        case .toRead: return nil
        }
    }

    /// Why the agent isn't hibernated, the first reason first; empty when it may be, as far as
    /// `facts` say. `manual`: the user chose Hibernate Now, so neither how long it has been idle
    /// nor its terminal being shown counts.
    static func blockers(_ f: HibernationFacts, manual: Bool = false) -> [HibernationBlocker] {
        var found: [HibernationBlocker] = []
        func block(_ blocked: Bool, _ kind: HibernationBlocker.Kind, _ reason: @autoclosure () -> String) {
            if blocked { found.append(HibernationBlocker(kind, reason())) }
        }
        block(!f.turnedOn, .turnedOff, "Hibernating idle agents is turned off in Settings → Advanced.")
        block(!f.thisHostHibernates, .otherHost, "This host doesn't hibernate agents.")
        block(!f.live, .notLive, "It's archived or has no conversation yet.")
        if case .other(let what) = f.role { block(true, .role, what) }
        if let goal = f.goal {
            let wake = goal.status == "snoozed" ? goal.snoozedUntil : goal.nextCheck
            // A goal waiting for the user is due whenever they answer, which wakes its lead; with no
            // answer, the 14-day keep-alive resumes it before Claude Code deletes its conversation.
            let user = goal.workState == .human
            block(goal.status != "active" && goal.status != "snoozed", .goal, "Its goal isn't open, or a goal above it is paused.")
            block(goal.asking, .waitsForUser, "An agent of its goal is asking you something.")
            block(goal.workState == .agent && !goal.background, .notWaiting, "Its goal isn't waiting for a check or for you, and doesn't run in the background.")
            block(goal.localTask, .localTask, "Its goal does a local task, or waits for one.")
            block(goal.replacingLead, .replacingLead, "Its goal's lead is being started or replaced.")
            block(wake == nil && !user, .noNextCheck, "Its goal has no next check.")
            if let wake {
                block(wake < f.now.addingTimeInterval(soonestCheck), .checkSoon, "Its goal's next check is due within 5 minutes.")
                block(f.provider == .claude && wake > f.now.addingTimeInterval(latestCheck) && !user, .checkFar, "Its goal's next check is more than 14 days away; Claude Code deletes old conversations.")
            }
        } else if f.role == .lead || f.role == .worker { block(true, .goal, "It has no goal.") }
        block(f.moving, .moving, "Its goal is moving to another host.")
        block(!f.connected, .notConnected, "It isn't connected.")
        block(f.provider.terminalHosted && f.connected && !f.canHold, .oldPlugin, "Its ymux plugin is from an earlier version; reconnect it.")
        block(!f.idle, .notIdle, "It's working.")
        // Resuming a conversation with no turn would collide with its `--session-id` (DESIGN §5).
        block(f.lastTurn == .none, .noTurnYet, "It hasn't taken a turn yet.")
        // One that ended with an error has ended; the history must show that error last (`ClaudeTurnHistory.Ending`).
        block(f.provider != .codex && f.lastTurn == .unfinished, .turnNotCompleted, "Its last turn didn't finish.")
        switch f.work {
        case .none: break
        case .some(let items): block(true, .ownWork, "It has work of its own: \(items.count) background task\(items.count == 1 ? "" : "s") or scheduled prompt\(items.count == 1 ? "" : "s").")
        case .unknown(let reasons):
            // Claude Code's own list, asked just before the stop, settles the one about schedules.
            let listable = f.canListSchedules && reasons.allSatisfy { $0 == ClaudeSessionWork.unfollowed }
            block(!listable, .workUnknown, "ymux doesn't know that nothing of its own is running: " + reasons.joined(separator: "; ") + ".")
        }
        if f.provider == .claude, let blocker = modeBlocker(f.permissionMode) { found.append(blocker) }
        block(f.question, .question, "It's asking something.")
        block(f.dispatching, .dispatching, "Something is being sent to it.")
        block(f.waitingForInbox, .waiting, "It's waiting for messages.")
        block(f.toolsRunning, .tools, "A ymux tool is running for it.")
        block(f.commandsPending, .commands, "It hasn't answered a ymux command yet.")
        block(f.externalTerminal, .externalTerminal, "It's open in another terminal.")
        block(f.restoring, .restoring, "It's still being restored.")
        block(f.undelivered, .undelivered, "An update or message for it isn't delivered, or not confirmed.")
        block(f.restarting, .restarting, "It's being restarted.")
        block(f.queued, .queued, "Claude Code has a message queued for it.")
        block(manual ? f.now.timeIntervalSince(f.lastUsed) < manualIdleTime : f.now.timeIntervalSince(f.lastActive) < idleTime, .recentlyActive,
              manual ? "It only just finished something." : "It was used less than 15 minutes ago.")
        block(f.viewed && !manual, .viewed, "Its terminal is shown.")
        // Not only a draft: a dialog or stashed text can't be seen from here.
        if let input = f.lastInput { block(f.lastTurnStart.map { $0 <= input } ?? true, .typed, "Something was typed or clicked in its terminal since its last turn began.") }
        return found
    }

    /// What the conversation's files must say: the last turn's end is recorded, in ymux and in
    /// Claude Code's own history, with nothing after it.
    static func blockers(turnEndsPending: Bool, turnInHistory: Bool) -> [HibernationBlocker] {
        (turnEndsPending ? [HibernationBlocker(.turnNotRecorded, "Its last turn's end isn't recorded yet.")] : [])
            + (turnInHistory ? [] : [HibernationBlocker(.transcript, "Claude Code's history doesn't show its last turn as finished.")])
    }

    static func piBlocker(_ report: Object, leaf: String) -> HibernationBlocker? {
        guard report["idle"] as? Bool == true, report["runningTools"] as? Int == 0,
              report["currentTurn"] is NSNull, report["pendingTurn"] is NSNull,
              let until = report["holdUntil"] as? Double, until > Date().timeIntervalSince1970 * 1000 else {
            return HibernationBlocker(.busy, "Pi didn't confirm it's idle.")
        }
        guard report["dialogs"] as? Int == 0 else { return HibernationBlocker(.question, "Pi has an open dialog.") }
        guard report["compacting"] as? Bool == false else { return HibernationBlocker(.compacting, "Pi is compacting its conversation.") }
        guard report["queued"] as? Bool == false else { return HibernationBlocker(.queued, "Pi has a message queued.") }
        guard report["draft"] as? Bool == false else { return HibernationBlocker(.draft, "Pi's prompt box may contain text.") }
        guard string(report["leaf"]) == leaf else { return HibernationBlocker(.transcript, "Pi's current conversation isn't fully saved.") }
        return nil
    }

    /// The plugin's last word, just before the stop.
    static func blockers(_ q: ClaudeQuiesce, mode: KnownPermissionMode) -> [HibernationBlocker] {
        var found: [HibernationBlocker] = []
        func block(_ blocked: Bool, _ kind: HibernationBlocker.Kind, _ reason: String) { if blocked { found.append(HibernationBlocker(kind, reason)) } }
        block(!q.idle || q.runningTools != 0, .busy, "Claude Code is busy.")
        block(q.draft != "", .draft, "There's text in its prompt box, or ymux can't tell.")
        block(q.compacting, .compacting, "It's compacting its conversation.")
        block(q.queued != 0, .queued, "Claude Code has a message queued for it.")
        block(!q.tasks.isEmpty || !q.schedules.isEmpty, .ownWork, "It has work of its own.")
        block(!q.unknown.isEmpty, .workUnknown, "ymux doesn't know that nothing of its own is running: " + q.unknown.joined(separator: "; ") + ".")
        block(q.surfaces != ["terminal"], .connectedElsewhere, "Its conversation is open elsewhere, or ymux can't tell.")
        if let reported = q.permissionMode { block(mode != .known(reported), .modeDiffers, "What's known of its permission mode doesn't agree.") }
        if let blocker = modeBlocker(mode == .toRead ? .unknown : mode) { found.append(blocker) }
        return found
    }
}
