import Foundation

extension Coordinator {
    func sessionAction(_ name: String, _ args: Object, caller: Session) async throws -> Object {
        if name == "switch_session_view" { return await switchSessionViews(args, caller: caller) }
        let goalID = string(args["goal_id"])
        if name == "restart_goal_lead" {
            try await restartGoalLead(goalID)
            return ["goal_id": goalID, "status": "restarted"]
        }
        let id = string(args["session_id"])
        guard let session = view.session(id), !session.isHistoryOnly else { throw YmuxError.message("Unknown or history-only session") }
        var result: Object = ["session_id": id]
        switch name {
        case "mark_session_read":
            guard !session.archived else { throw YmuxError.message("Choose an active session") }
            acknowledge(id)
            result["status"] = "read"
        case "refresh_session":
            guard !session.archived, view.canStartWork(provider: session.provider) else { throw YmuxError.message("Choose a session with an available provider") }
            do { try await refresh(id) } catch { throw YmuxError.message("Could not refresh the agent. Check the provider connection.") }
            result["status"] = "refreshed"
        case "reload_session_feed":
            guard !session.archived, !session.isHibernated, session.usesNativeFeed, !session.threadID.isEmpty else { throw YmuxError.message("Choose an active agent panel") }
            await reloadSessionFeed(id)
            result["status"] = "reload_requested"
        case "change_session_model":
            guard id != caller.id, !session.archived, let choice = try requestedModel(args) else {
                throw YmuxError.message("Choose another active session and an enabled model")
            }
            try await changeModel(id, to: choice)
            result["status"] = "updated"
            result["model"] = view.session(id)?.modelChoice.map(Self.modelTriple)
        case "hibernate_session":
            try await hibernateNow(id)
            guard view.session(id)?.isHibernated == true else { throw YmuxError.message("Agent did not hibernate") }
            result["status"] = "hibernated"
        case "resume_session":
            guard session.isHibernated else { throw YmuxError.message("Choose a hibernated agent") }
            try await wake(id, for: .user)
            result["status"] = "resumed"
        case "archive_session", "unarchive_session":
            // The menu toggles. A repeated request with a different call ID must remain idempotent.
            let archive = name == "archive_session"
            if archive != session.archived {
                if archive, view.hasBackgroundWork(session) || switchingModels.contains(id) || restartingAgents.contains(id) {
                    throw YmuxError.message("Wait for background work or restart to finish before archiving")
                }
                try archiveSettledSession(id)
            }
            result["status"] = archive ? "archived" : "unarchived"
            result["changed"] = archive != session.archived
        case "set_session_pinned":
            guard !session.archived, goalCanvasSessions(goalID).contains(where: { $0.id == id }) else {
                throw YmuxError.message("Choose a live agent on this goal's canvas")
            }
            let pinned = args["pinned"] as? Bool == true
            if pinned || state.goalPinnedSessionIDs?[goalID] == id { try pinSession(pinned ? id : nil, forGoal: goalID) }
            result["goal_id"] = goalID
            result["status"] = pinned ? "pinned" : "unpinned"
        default: throw YmuxError.message("Unknown session action")
        }
        return result
    }

    private func switchSessionViews(_ args: Object, caller: Session) async -> Object {
        let panel = string(args["view"]) == "chat_ui", interrupt = string(args["on_running"]) == "interrupt"
        let providers = args["providers"] as? [String]
        var ids = args["session_ids"] as? [String] ?? []
        if let id = args["session_id"] as? String { ids.append(id) }
        var goals = args["goal_ids"] as? [String] ?? []
        if let id = args["goal_id"] as? String { goals.append(id) }
        if args["all_open_goals"] as? Bool == true { goals = (state.goals ?? []).filter { $0.status != "done" }.map(\.id) }
        var results: [Object] = [], seen = Set<String>()
        for goalID in goals where seen.insert(goalID).inserted {
            guard let goal = view.goal(goalID) else {
                results.append(["goal_id": goalID, "status": "failed", "reason": "Unknown goal"])
                continue
            }
            let agents = goalAssociatedSessions(goal)
            if agents.isEmpty { results.append(["goal_id": goalID, "status": "skipped", "reason": "No assigned agents"]) }
            ids += agents.map(\.id)
        }
        seen.removeAll()
        for id in ids where seen.insert(id).inserted {
            guard let session = view.session(id) else {
                results.append(["session_id": id, "status": "failed", "reason": "Unknown session"])
                continue
            }
            if let providers, !providers.contains(session.provider.rawValue) { continue }
            var item = await switchSessionView(session, panel: panel, interrupt: interrupt, caller: caller)
            item["session_id"] = id
            item["provider"] = session.provider.rawValue
            item["goal_id"] = session.coordinatorGoalID ?? session.goalID
            results.append(item)
        }
        return ["view": string(args["view"]), "results": results]
    }

    private func switchSessionView(_ session: Session, panel: Bool, interrupt: Bool, caller: Session) async -> Object {
        var interrupted = false
        func skip(_ reason: String) -> Object { ["status": "skipped", "reason": reason, "interrupted": interrupted] }
        let id = session.id
        if session.isHistoryOnly { return skip("History-only session") }
        if session.archived { return skip("Archived session") }
        if !session.provider.canUsePanel {
            return ["status": panel ? "already_in_mode" : "skipped", "reason": "Antigravity always uses Chat UI"]
        }
        if session.threadID.isEmpty { return skip("No bound conversation") }
        if session.usesNativeFeed == panel { return ["status": "already_in_mode"] }
        if id == caller.id { return skip("Cannot switch the calling manager during its own turn") }
        do {
            if isHeldUp(id) { return skip("Answer the agent's open request first.") }
            if view.hasBackgroundWork(session) { return skip("A background task is running or a turn is starting.") }
            if agentIsRunning(session) {
                guard interrupt, session.activeTurn != nil else { return skip("Agent is running or busy. Wait until idle.") }
                guard !switchingModels.contains(id), !inFlight.contains(id), !restartingAgents.contains(id) else {
                    return skip("Wait for pending model changes, restarts or dispatches.")
                }
                try await interruptAndWait(id)
                interrupted = true
            }
            guard let live = view.session(id), live.threadID == session.threadID, live.provider == session.provider,
                  !agentIsRunning(live), live.activity == "Idle", !restartingAgents.contains(id) else {
                return skip("Conversation changed or idle state is unconfirmed")
            }
            if let blocker = headlessBlocker(id) { return skip(blocker) }
            try await setHeadless(id, panel)
            return ["status": "switched", "interrupted": interrupted]
        } catch {
            // A terminal can fail to reconnect after the new mode was saved.
            return ["status": "failed", "reason": error.localizedDescription, "interrupted": interrupted,
                    "current_view": view.session(id)?.usesNativeFeed == true ? "chat_ui" : "terminal"]
        }
    }
}
