import Foundation
import YmuxPrompts

/// ymux's own share of an agent's context (#118). A long goal's lead re-reads
/// the same goal, discussion and inbox after every trigger, and each read used
/// to repeat everything. Reads now abbreviate content the same thread already
/// received, and stable role instructions live in Codex's `developerInstructions`
/// (refreshed at idle turn boundaries via `thread/unsubscribe` + `thread/resume`
/// when they change). Read memory is per thread until its next compaction, which
/// drops tool output; the memory is in-process, so a restart sends reads once again.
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

    func noteCodexCompaction(_ index: Int, threadID: String, turnID: String) {
        callLedgers[state.sessions[index].id]?.resetSegment()
        compactionTurns[state.sessions[index].id] = turnID
        forgetDeliveredContext(threadID: threadID)
        forgetContext(index)
    }

    func forgetDeliveredContext(threadID: String) {
        deliveredReads[threadID] = nil
        var forgot = false
        for i in state.sessions.indices where state.sessions[i].seenDiscussion?.threadID == threadID { state.sessions[i].seenDiscussion = nil; forgot = true }
        // A review reply then recaps its thread once (#188).
        for i in state.sessions.indices where state.sessions[i].seenReview?.threadID == threadID { state.sessions[i].seenReview = nil; forgot = true }
        for i in state.sessions.indices where state.sessions[i].readGuides?.threadID == threadID { state.sessions[i].readGuides = nil; forgot = true }
        if forgot { saveUI() }
    }

    /// Only Codex reports compaction, which is what makes the memory safe.
    func abbreviateRepeatedRead(_ name: String, args: Object, value: Any, session: Session) -> Any {
        guard session.provider == .codex, !session.threadID.isEmpty, var result = value as? Object,
              result["evidence_id"] == nil,
              ["ymux_read_goal", "ymux_read_goal_ledger", "ymux_read_inbox", "ymux_wait_for_updates"].contains(name) else { return value }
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
        case "ymux_read_goal":
            let goal = string(result["id"])
            let page = [string(args["after_worker_id"]), string(args["after_child_id"]), String(args["limit"] as? Int ?? 20),
                        String(args["include_archived_workers"] as? Bool ?? false)].joined(separator: "|")
            var unchanged: [String] = []
            // Keep identity, current state, cross-goal trust warnings and the review reordering baseline.
            for field in result.keys.sorted() where !["id", "title", "revision", "status", "work_state", "review_state", "reviews", "worker_evidence", "other_goal", "other_goal_note", "owner_replacement_pending"].contains(field) {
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
            entries(&result, "messages", key: { "inbox:" + string($0["id"]) }, content: { $0 })
        }
        if abbreviated { result["repeated_content"] = Self.repeatedReadNote }
        let candidate = jsonText(result)
        // The list of field names and the explanation can outweigh a small hit.
        let original = abbreviated ? jsonText(value) : candidate
        let useDelta = abbreviated && candidate.utf8.count < original.utf8.count
        if (useDelta ? candidate : original).count <= Self.repeatedReadLimit {
            deliveredReads[session.threadID] = seen.merging(delivered) { $1 }
        }
        return useDelta ? result : value
    }

    /// The session's instructions as ymux would send them now.
    func currentInstructions(_ session: Session) -> String {
        Self.instructions(for: session, routing: routingInstructions(for: session))
    }
    /// Fingerprint persisted for a Codex thread whose `developerInstructions` were
    /// already confirmed (not an older `viaTurn` per-turn fallback).
    func persistedCodexPolicyDigest(_ session: Session) -> String? {
        guard let history = session.contextHistory,
              history.held.threadID == session.threadID,
              history.viaTurn != true,
              history.loss == nil else { return nil }
        return history.held.digest
    }
    /// True when the Codex thread already holds the current instructions in its
    /// `developerInstructions` (either recorded in memory or persisted from an
    /// earlier ymux run).
    func threadHoldsPolicy(_ session: Session) -> Bool {
        guard session.provider == .codex, !session.threadID.isEmpty else { return false }
        guard Self.hasInstructions(session) else { return true }
        let expected = Self.fingerprint(currentInstructions(session))
        return (threadPolicies[session.threadID] ?? persistedCodexPolicyDigest(session)) == expected
    }
    func notePolicy(_ session: Session, threadID: String) {
        guard session.provider == .codex, !threadID.isEmpty, Self.hasInstructions(session) else { return }
        let text = currentInstructions(session)
        let digest = Self.fingerprint(text)
        threadPolicies[threadID] = digest
        if let index = state.sessions.firstIndex(where: { $0.id == session.id && $0.threadID == threadID }),
           state.sessions[index].contextHistory?.held.threadID != threadID {
            noteApplicationContext(
                index,
                threadID: threadID,
                sent: SentApplicationContext(digest: digest, parts: applicationContextParts(state.sessions[index]), bytes: text.utf8.count),
                turnID: nil,
                viaTurn: false,
                didSend: false
            )
        }
    }
    /// Records the initial `developerInstructions` baseline on `contextHistory` once
    /// the session holds its real Codex `threadID`.
    func noteCodexBaselineContextIfNeeded(_ session: Session) {
        guard session.provider == .codex, !session.threadID.isEmpty, Self.hasInstructions(session),
              let index = state.sessions.firstIndex(where: { $0.id == session.id && $0.threadID == session.threadID }),
              state.sessions[index].contextHistory?.held.threadID != session.threadID,
              let digest = threadPolicies[session.threadID] else { return }
        let text = currentInstructions(state.sessions[index])
        noteApplicationContext(
            index,
            threadID: session.threadID,
            sent: SentApplicationContext(digest: digest, parts: applicationContextParts(state.sessions[index]), bytes: text.utf8.count),
            turnID: nil,
            viaTurn: false,
            didSend: false
        )
    }
    /// Refreshes a Codex thread's `developerInstructions` at an idle turn boundary when
    /// the stable instructions changed or were not yet confirmed on the thread.
    /// Unsubscribes first so Codex reloads the thread config instead of rejoining an
    /// already-loaded in-memory thread with stale `developerInstructions` (verified on
    /// Codex `app-server` 0.180.0). Never runs during an active turn or steer.
    func refreshCodexDeveloperInstructionsIfNeeded(_ session: Session) async throws {
        guard session.provider == .codex, !session.threadID.isEmpty, Self.hasInstructions(session),
              session.activeTurn == nil else { return }
        if threadHoldsPolicy(session) {
            noteCodexBaselineContextIfNeeded(session)
            return
        }
        await unloadingThreads[session.id]?.value
        // Unload from in-memory cache so `thread/resume` applies the new `developerInstructions`.
        _ = try? await client.call("thread/unsubscribe", ["threadId": session.threadID], timeout: 10)
        do {
            _ = try await resumeWithoutTurns(session)
        } catch {
            guard client.connected, !error.localizedDescription.contains("timed out") else { throw error }
            _ = try await fullResume(session)
        }
        let latest = state.sessions.first(where: { $0.id == session.id }) ?? session
        guard latest.threadID == session.threadID else { return }
        let text = currentInstructions(latest)
        let digest = Self.fingerprint(text)
        threadPolicies[session.threadID] = digest
        if let index = state.sessions.firstIndex(where: { $0.id == session.id && $0.threadID == session.threadID }) {
            let old = state.sessions[index].contextHistory.flatMap { $0.held.threadID == session.threadID ? $0 : nil }
            noteApplicationContext(
                index,
                threadID: session.threadID,
                sent: SentApplicationContext(digest: digest, parts: applicationContextParts(latest), bytes: text.utf8.count),
                turnID: nil,
                viaTurn: false,
                didSend: old != nil && (old?.held.digest != digest || old?.viaTurn == true || old?.loss != nil)
            )
        }
    }

    /// Turn parameters carrying only transient per-turn context (handoff, manager inbox,
    /// other managers, and pre-#464 older lead routing). Stable instructions travel via
    /// `developerInstructions` on `thread/start` and idle `thread/resume`.
    func turnParameters(_ params: Object, session: Session) -> Object {
        var params = Self.withSessionPolicy(params, session: session)
        var context = object(params["additionalContext"])
        if let note = managerInboxPrompt(session) { Self.addContext(note, prefix: "ymux.manager-inbox", to: &context) }
        if let note = otherManagerContext(session) { Self.addContext(note, prefix: "ymux.other-managers", to: &context) }
        if let routing = olderLeadRouting(session) { Self.addContext(routing, prefix: "ymux.routing", to: &context) }
        if !context.isEmpty {
            params["additionalContext"] = context
            let sent = context.filter { $0.key.hasPrefix("ymux.") }
            if !sent.isEmpty {
                let log = ledger(session.id)
                log.interrupt()
                log.document("Turn context", jsonText(sent), source: "ymux · additionalContext")
            }
        }
        return params
    }
    /// The user's routing instructions for a lead whose Codex thread started before the goal_routing
    /// guide (#464): with each prompt while it routes the goal, so its policy stays the same.
    func olderLeadRouting(_ session: Session) -> String? {
        guard !Self.hasGoalGuideTopics(session), isRoutingLead(session), !userRouting.isEmpty else { return nil }
        return Prompt.olderCodexRouting.text(["routing_instructions": .text(userRouting)])
    }
}
