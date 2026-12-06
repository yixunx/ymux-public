import Foundation

/// ymux's own share of an agent's context (#118). A long goal's lead re-reads
/// the same goal, discussion and inbox after every trigger, and each read used
/// to repeat everything. Reads now abbreviate content the same thread already
/// received, and the role policy is sent per turn only when the thread lacks it.
/// Both are remembered per thread until its next compaction, which drops tool
/// output; the memory is in-process, so a restart sends everything once again.
@MainActor extension Coordinator {
    nonisolated static let repeatedReadMinimum = 200
    /// Larger results may be clipped in the provider's history, so they are not remembered.
    nonisolated static let repeatedReadLimit = 24000
    /// No opt-out: compaction and rollback, the only ways a thread loses earlier
    /// output, reset the memory. An offered `full` flag was passed on every read.
    nonisolated static let repeatedReadNote = "Entries listed in unchanged_ids and fields named in unchanged_fields are identical to an earlier ymux result in this conversation and are omitted; use that earlier result."

    nonisolated static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }

    func forgetDeliveredContext(threadID: String) {
        deliveredReads[threadID] = nil
        var forgot = false
        for i in state.sessions.indices where state.sessions[i].seenDiscussion?.threadID == threadID { state.sessions[i].seenDiscussion = nil; forgot = true }
        // A review reply then recaps its thread once (#188).
        for i in state.sessions.indices where state.sessions[i].seenReview?.threadID == threadID { state.sessions[i].seenReview = nil; forgot = true }
        if forgot { saveUI() }
        if threadPolicies[threadID]?.viaTurn == true { threadPolicies[threadID] = nil }
    }

    /// Only Codex reports compaction, which is what makes the memory safe.
    func abbreviateRepeatedRead(_ name: String, args: Object, value: Any, session: Session) -> Any {
        guard session.provider == .codex, !session.threadID.isEmpty, var result = value as? Object,
              ["ymux_read_goal", "ymux_update_goal", "ymux_read_goal_ledger", "ymux_read_inbox", "ymux_wait_for_updates"].contains(name) else { return value }
        let seen = deliveredReads[session.threadID] ?? [:]
        var delivered: [String: String] = [:], abbreviated = false
        func repeated(_ key: String, _ content: Any, minimum: Int = Self.repeatedReadMinimum) -> Bool {
            let text = jsonText(content), print = Self.fingerprint(text)
            delivered[key] = print
            let hit = text.count > minimum && seen[key] == print
            if hit { abbreviated = true }
            return hit
        }
        /// Unchanged entries collapse into their IDs, in order.
        func entries(_ container: inout Object, _ field: String, key: (Object) -> String, content: (Object) -> Any) {
            guard let list = container[field] as? [Object] else { return }
            var kept: [Object] = [], unchanged: [String] = []
            for entry in list { if repeated(key(entry), content(entry)) { unchanged.append(string(entry["id"])) } else { kept.append(entry) } }
            container[field] = kept
            if !unchanged.isEmpty { container["unchanged_ids"] = unchanged }
        }
        switch name {
        case "ymux_read_goal", "ymux_update_goal":
            let goal = string(result["id"])
            let page = [string(args["after_worker_id"]), string(args["after_child_id"]), String(describing: args["limit"] ?? "")].joined(separator: "|")
            var unchanged: [String] = []
            // Identity, current state and the review reordering baseline always appear.
            for field in result.keys.sorted() where !["id", "title", "revision", "status", "work_state", "review_state", "reviews", "worker_evidence"].contains(field) {
                guard let content = result[field], repeated("goal:\(goal):\(field)" + (["workers", "next_worker_id", "subgoals", "next_child_id"].contains(field) ? ":" + page : ""), content, minimum: 0) else { continue }
                result.removeValue(forKey: field); unchanged.append(field)
            }
            if !unchanged.isEmpty { result["unchanged_fields"] = unchanged }
            if var evidence = result["worker_evidence"] as? Object {
                entries(&evidence, "entries", key: { "evidence:" + string($0["id"]) }, content: { $0 }); result["worker_evidence"] = evidence
            }
        case "ymux_read_goal_ledger":
            let goal = string(result["goal_id"])
            entries(&result, "entries", key: { "ledger:\(goal):" + string($0["id"]) }, content: { $0 })
        default:
            if let note = result["note"], repeated("inbox-note", note) { result.removeValue(forKey: "note") }
            entries(&result, "messages", key: { "inbox:" + string($0["id"]) }, content: { $0 })
        }
        if abbreviated { result["repeated_content"] = Self.repeatedReadNote }
        if jsonText(result).count <= Self.repeatedReadLimit { deliveredReads[session.threadID] = seen.merging(delivered) { $1 } }
        return result
    }

    /// The session's instructions as ymux would send them now.
    func currentInstructions(_ session: Session) -> String {
        Self.instructions(for: session, routing: routingInstructions(for: session), conditions: instructionConditions(for: session))
    }
    /// What ymux knows now that decides the conditional parts of a session's instructions (#394).
    /// Only facts that change rarely, so the policy isn't sent again and again: a lead's goal
    /// having no project, running in the background or having a guided review; for a manager,
    /// its own open goals, and whether the user has schedules or remote hosts.
    func instructionConditions(for session: Session) -> InstructionConditions {
        guard session.manager, !session.isStandalone else { return .all }
        var conditions = InstructionConditions()
        if let id = session.coordinatorGoalID {
            guard let goal = state.goals?.first(where: { $0.id == id }) else { return .all }
            conditions.routesGoal = goalProjectIDs(goal).isEmpty
            conditions.backgroundGoal = goalRunsInBackground(goal)
            conditions.reviewsGoal = !(goal.reviewGuides ?? []).isEmpty
        } else {
            let own = (state.goals ?? []).filter { $0.managerID == session.id && $0.status != "done" }
            conditions.backgroundGoal = own.contains(where: goalRunsInBackground)
            conditions.reviewsGoal = own.contains { !($0.reviewGuides ?? []).isEmpty }
            conditions.scheduledGoals = !scheduledGoals.isEmpty
            conditions.remoteHosts = !(remoteHosts?() ?? []).isEmpty
        }
        return conditions
    }
    /// True when the thread started with the current policy as developer
    /// instructions, or received it per turn since its last compaction.
    func threadHoldsPolicy(_ session: Session) -> Bool {
        session.provider == .codex && !session.threadID.isEmpty
            && threadPolicies[session.threadID]?.fingerprint == Self.fingerprint(currentInstructions(session))
    }
    func notePolicy(_ session: Session, threadID: String, viaTurn: Bool) {
        guard session.provider == .codex, !threadID.isEmpty, Self.hasInstructions(session), !viaTurn || !session.isStandalone else { return }
        threadPolicies[threadID] = (Self.fingerprint(currentInstructions(session)), viaTurn)
    }
    /// Turn parameters carrying the role policy only when the thread lacks it.
    func turnParameters(_ params: Object, session: Session) -> (params: Object, sendsPolicy: Bool) {
        let sends = !threadHoldsPolicy(session)
        var params = Self.withSessionPolicy(params, session: session, includePolicy: sends, routing: routingInstructions(for: session), conditions: instructionConditions(for: session))
        if let note = managerInboxPrompt(session) {
            var context = object(params["additionalContext"])
            Self.addContext(note, prefix: "ymux.manager-inbox", to: &context)
            params["additionalContext"] = context
        }
        return (params, sends && !session.isStandalone)
    }
}
