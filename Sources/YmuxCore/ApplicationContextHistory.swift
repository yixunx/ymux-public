import Foundation
import YmuxProtocol

/// Digests of the parts we can name in the discussion. No instruction text is saved here.
/// A record from before #464 also has digests of the default model, handoff and inbox, and the goal
/// state its text depended on; nothing in the text does any more, so they aren't read.
struct ApplicationContextParts: Codable, Equatable {
    var version: String
    var policy: String
    var routing: String
    /// An earlier ymux (after a downgrade, or the host a goal moves to) can't read a session whose
    /// record lacks this; its values mean nothing now.
    private var conditions: [String: Bool]? = ["routesGoal": true, "backgroundGoal": true, "reviewsGoal": true, "scheduledGoals": true, "remoteHosts": true]

    init(version: String, policy: String, routing: String) {
        self.version = version; self.policy = policy; self.routing = routing
    }
    /// `lead` is false for the goal manager, the only one whose text has the routing instructions.
    func changes(from old: Self, lead: Bool) -> [String] {
        var reasons: [String] = []
        if policy != old.policy, version != old.version { reasons.append("ymux was updated (\(old.version) → \(version)).") }
        if !lead, routing != old.routing { reasons.append("The routing instructions were edited.") }
        return reasons
    }
}

enum ApplicationContextLoss: String, Codable {
    case compacted, rolledBack, restarted

    var reason: String {
        switch self {
        case .compacted: return "The conversation was compacted."
        case .rolledBack: return "The Codex conversation was rolled back."
        case .restarted: return "ymux or the agent restarted without a record of what the conversation held."
        }
    }
}

struct ApplicationContextHistory: Codable, Equatable {
    struct Pending: Codable, Equatable {
        var turnID: String?
        var report: HostAPI.ContextResend
    }

    var held: HeldContext
    var parts: ApplicationContextParts?
    var loss: ApplicationContextLoss?
    var viaTurn: Bool?
    var lastReceipt: String?
    var pending: [Pending]?
}

struct SentApplicationContext {
    var digest: String
    var parts: ApplicationContextParts?
    var bytes: Int
}

@MainActor extension Coordinator {
    func observesApplicationContext(_ session: Session) -> Bool {
        session.manager && !session.isStandalone && (session.coordinatorGoalID != nil || session.isGoalManager)
    }

    func applicationContextParts(_ session: Session) -> ApplicationContextParts {
        ApplicationContextParts(version: client.ymuxVersion, policy: Self.fingerprint(Self.instructions(for: session)),
                                routing: Self.fingerprint(routingInstructions(for: session)))
    }

    func invalidateApplicationContext(_ index: Int, threadID: String, cause: ApplicationContextLoss, viaTurnOnly: Bool = false) {
        let session = state.sessions[index]
        guard session.threadID == threadID, observesApplicationContext(session) else { return }
        var history = session.contextHistory
        if history?.held.threadID != threadID, let held = session.claudeHeldContext, held.threadID == threadID {
            history = ApplicationContextHistory(held: held)
        }
        guard var history, history.held.threadID == threadID, !viaTurnOnly || history.viaTurn == true else { return }
        // Both Codex compaction notifications can report the same event.
        guard history.loss != cause else { return }
        history.loss = cause
        state.sessions[index].contextHistory = history
        saveUI()
    }

    /// Called after delivery confirmation. The provider's policy/held-context cache is independent
    /// of this history: observing, losing or restoring a receipt never tells a provider to send.
    func noteApplicationContext(_ index: Int, threadID: String, sent: SentApplicationContext, turnID: String?,
                                receipt: String? = nil, viaTurn: Bool = false, didSend: Bool = true,
                                lostOnRestart: Bool = false, now: Date = Date()) {
        let session = state.sessions[index]
        guard !threadID.isEmpty, session.threadID == threadID, observesApplicationContext(session) else { return }
        let old = session.contextHistory.flatMap { $0.held.threadID == threadID ? $0 : nil }
            ?? session.claudeHeldContext.flatMap { $0.threadID == threadID ? ApplicationContextHistory(held: $0) : nil }
        if let receipt, receipt == old?.lastReceipt { return }
        var history = ApplicationContextHistory(held: HeldContext(threadID: threadID, digest: sent.digest), parts: sent.parts,
                                                viaTurn: viaTurn, lastReceipt: receipt, pending: old?.pending)
        if let old, didSend {
            let changed = old.held.digest != sent.digest
            let changes = changed ? (old.parts.flatMap { before in sent.parts?.changes(from: before, lead: session.coordinatorGoalID != nil) } ?? []) : []
            var reasons = (old.loss ?? (lostOnRestart ? .restarted : nil)).map { [$0.reason] } ?? []
            reasons += changes
            if reasons.isEmpty {
                reasons = [changed ? "The text changed. ymux couldn’t tell which part changed." : "ymux couldn’t tell why the context was sent again."]
            }
            let report = HostAPI.ContextResend(sentAt: now, reasons: reasons, bytes: sent.bytes, earlierTurn: false)
            if !attachContextResend(report, to: session, turnID: turnID) {
                history.pending = (history.pending ?? []) + [.init(turnID: turnID, report: report)]
            }
        }
        if session.contextHistory != history {
            state.sessions[index].contextHistory = history
            saveUI()
        }
    }

    /// If a turn was quick enough to post before the provider's receipt, update its first post.
    private func attachContextResend(_ report: HostAPI.ContextResend, to session: Session, turnID: String?) -> Bool {
        let prefix = session.threadID + "/"
        let turn = turnID.flatMap { $0.isEmpty ? nil : prefix + $0 }
        func annotate(_ entries: inout [GoalLedgerEntry]) -> String? {
            let firstInTurn = turn.flatMap { key in
                entries.firstIndex { $0.authorID == session.id && $0.contextTurnID == key }
            }
            // A native prompt can start a new turn while the previous turn's report
            // still waits for the transport. Its first post can already be visible.
            let firstAfterSend = entries.firstIndex {
                $0.authorID == session.id && $0.contextTurnID?.hasPrefix(prefix) == true && $0.createdAt >= report.sentAt
            }
            guard let index = firstInTurn ?? firstAfterSend else { return nil }
            var attached = report
            attached.earlierTurn = firstInTurn == nil
            entries[index].contextResends = ((entries[index].contextResends ?? []) + [attached]).sorted { $0.sentAt < $1.sentAt }
            return entries[index].id
        }
        if let goalID = session.coordinatorGoalID, let goal = state.goals?.firstIndex(where: { $0.id == goalID }),
           var entries = state.goals?[goal].ledgerEntries, let entryID = annotate(&entries) {
            state.goals?[goal].ledgerEntries = entries
            ledgerEntryChanged?(goalID, entryID)
            return true
        }
        if session.isGoalManager, let path = discussionPath(session.id), state[keyPath: path]?.sessionID == session.id,
           var entries = state[keyPath: path]?.entries, annotate(&entries) != nil {
            state[keyPath: path]?.entries = entries
            return true
        }
        return false
    }

    func labelContextResends(_ post: inout GoalLedgerEntry, for session: Session, turnID: String?, earlier: ArraySlice<GoalLedgerEntry>) {
        guard let turnID, !turnID.isEmpty, post.authorID == session.id else { return }
        let turn = session.threadID + "/" + turnID
        guard !earlier.contains(where: { $0.authorID == session.id && $0.contextTurnID == turn }) else { return }
        post.contextTurnID = turn
        guard var history = session.contextHistory, history.held.threadID == session.threadID,
              let pending = history.pending, let index = state.sessions.firstIndex(where: { $0.id == session.id }) else { return }
        post.contextResends = pending.map { resend in
            var report = resend.report
            report.earlierTurn = resend.turnID != turnID
            return report
        }.sorted { $0.sentAt < $1.sentAt }
        history.pending = nil
        state.sessions[index].contextHistory = history
    }
}
