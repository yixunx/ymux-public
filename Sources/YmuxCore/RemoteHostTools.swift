import Foundation
import YmuxProtocol

/// The goal manager's remote hosts (#282): what the user does in New goal with a remote
/// host chosen (`NewGoalHostChooser`), the top-level goal manager does with these tools,
/// through the same `RemoteHost.createGoal`. It also reads those hosts' goals as the
/// sidebar shows them. The app supplies the hosts (`remoteHosts`); without it there are none.
@MainActor extension Coordinator {
    static let remoteHostToolNames = ["ymux_list_hosts", "ymux_create_host_goal", "ymux_read_host_goals"]
    /// How long `ymux_create_host_goal` waits for the host to confirm the new goal.
    static var hostGoalConfirmTimeout: TimeInterval = 15
    /// What `RemoteHost.build` marks a goal with until the host has it.
    static let waitingToSend = "Waiting to send"

    static var remoteHostTools: [Object] {
        func tool(_ name: String, _ description: String, _ props: Object, _ required: [String]) -> Object { ["name": name, "description": description, "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]] }
        let text: Object = ["type": "string"]
        return [
            tool("ymux_list_hosts", "List the remote ymuxd hosts this Mac shows beside its own goals (Settings → Remote hosts): host_id, name, link (connected, connecting or offline, with the reason), ymux version, and the host's projects and models (from its last snapshot while offline), with its default model and goal counts. archived: true marks a project archived there; use one only when the user names it. This Mac's own goals and projects aren't listed here.", [:], []),
            tool("ymux_create_host_goal", "Create a goal that runs on a remote host, as the user does in New goal with that host chosen. Only when the user names the host or their routing instructions send that kind of work there. The host's own goal manager provisions the lead there; it isn't one of your goals, and the user replies to it in the app. host_id, project_ids and provider/model/effort come from ymux_list_hosts (omit the model for the host's default; omit project_ids to let the lead choose, or set new_project to have it create one). work_state human with human_action makes the user go first, as New goal’s “You go first” (needs the host's ymux to support it); default agent. Returns goal_id and status: created (the host confirmed it), sent (no answer yet) or queued (the host is offline; it's created when the host reconnects). Don't create a sent or queued goal again: ymux_read_host_goals shows it.", ["host_id": text, "title": text, "description": text, "project_ids": ["type": "array", "items": text], "new_project": ["type": "boolean"], "provider": text, "model": text, "effort": text, "work_state": text, "human_action": text], ["host_id", "title", "description"]),
            tool("ymux_read_host_goals", "Read a remote host's goals as the sidebar shows them. Without goal_id: compact summaries (status active by default, or snoozed/done/all; optional title query). Goals created while the host was offline show as queued. With goal_id: that goal's description, lead, requests to the user, artifacts and newest discussion posts. Read-only: the user replies to and completes remote goals in the app.", ["host_id": text, "goal_id": text, "status": text, "query": text], ["host_id"]),
        ]
    }

    func remoteHostTool(_ name: String, manager: Session, args: Object) async throws -> Object {
        guard manager.coordinatorGoalID == nil else { throw YmuxError.message("Only the goal manager uses remote hosts") }
        let hosts = remoteHosts?() ?? []
        if name == "ymux_list_hosts" {
            var result: Object = ["hosts": hosts.map(Self.hostInfo)]
            if hosts.isEmpty { result["note"] = "No remote hosts. The user adds them in this Mac's Settings → Remote hosts." }
            return result
        }
        let hostID = string(args["host_id"])
        guard let host = hosts.first(where: { $0.config.id == hostID }) else { throw YmuxError.message("Unknown host_id \(hostID.debugDescription); use one from ymux_list_hosts") }
        if name == "ymux_read_host_goals" { return Self.hostGoals(host, args: args) }
        return try await createHostGoal(host, args: args)
    }

    private func createHostGoal(_ host: RemoteHost, args: Object) async throws -> Object {
        let name = host.config.name
        // Offline, the goal waits in the host's queue as New goal's does, checked against the last snapshot.
        guard host.updatedAt != nil || host.link == .connected else {
            throw YmuxError.message("\(name) hasn't been reached yet, so its projects and models aren't known. Nothing was created; try again once ymux_list_hosts shows it connected.")
        }
        let title = string(args["title"]).trimmingCharacters(in: .whitespacesAndNewlines), detail = string(args["description"])
        guard !title.isEmpty, title.count <= 200, detail.count <= 8000 else { throw YmuxError.message("Use a title of 1–200 characters and a description up to 8000 characters") }
        let view = host.view
        var projectIDs: [String] = []
        for id in args["project_ids"] as? [String] ?? [] where !projectIDs.contains(id) {
            guard view.projects.contains(where: { $0.id == id }) else { throw YmuxError.message("\(name) has no project \(id.debugDescription); use a project id from ymux_list_hosts for this host") }
            projectIDs.append(id)
        }
        let newProject = args["new_project"] as? Bool ?? false
        if newProject && !projectIDs.isEmpty { throw YmuxError.message("Pass new_project only without project_ids") }
        var choice: ModelChoice?
        if args["provider"] != nil || args["model"] != nil || args["effort"] != nil {
            choice = view.availableModelChoices.first { $0.provider.rawValue == string(args["provider"]) && $0.model == string(args["model"]) && $0.effort == string(args["effort"]) }
            guard choice != nil else { throw YmuxError.message("\(name) doesn't offer that provider/model/effort; choose one of its models from ymux_list_hosts, or omit them for its default") }
        }
        let workState = GoalWorkState(rawValue: string(args["work_state"]).isEmpty ? "agent" : string(args["work_state"]))
        guard let workState, [.agent, .human].contains(workState) else { throw YmuxError.message("work_state is agent or human for a new goal") }
        let action = string(args["human_action"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if workState == .human { guard !action.isEmpty, action.count <= 2000 else { throw YmuxError.message("work_state human needs human_action: what the user does first (up to 2000 characters)") } }
        else if !action.isEmpty { throw YmuxError.message("Pass human_action only with work_state human") }
        let goal = try host.createGoal(title: title, detail: detail, projectIDs: projectIDs, workState: workState, humanAction: action, modelChoice: choice, newProject: newProject, consumingDraft: nil, id: nil)
        if case .offline = host.link {
            return ["host_id": host.config.id, "goal_id": goal.id, "goal_link": goal.discussionLink, "status": "queued",
                    "note": "\(name) is offline, so the goal waits in this Mac's queue for it, as New goal's does, and is created when the host reconnects. Don't create it again; ymux_read_host_goals shows it as queued until then."]
        }
        // The host answers in its own time; wait briefly so a refusal reaches the manager, not only the window.
        let deadline = Date().addingTimeInterval(Self.hostGoalConfirmTimeout)
        while Date() < deadline {
            if case .failed(let failure)? = await host.client.outcomes[goal.id] { throw YmuxError.message("\(name) didn't create the goal: \(failure.message)") }
            if host.view.state.goals?.contains(where: { $0.id == goal.id && $0.ownerSetupError != Self.waitingToSend }) == true {
                return ["host_id": host.config.id, "goal_id": goal.id, "goal_link": goal.discussionLink, "status": "created"]
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return ["host_id": host.config.id, "goal_id": goal.id, "goal_link": goal.discussionLink, "status": "sent",
                "note": "\(name) hasn't confirmed it yet; the command stays queued. Check with ymux_read_host_goals before creating it again."]
    }

    static func hostInfo(_ host: RemoteHost) -> Object {
        let view = host.view
        var info: Object = ["host_id": host.config.id, "name": host.config.name]
        switch host.link {
        case .connected: info["link"] = "connected"
        case .connecting: info["link"] = "connecting"
        case .offline(let reason): info["link"] = "offline"; info["offline_reason"] = reason ?? NSNull()
        }
        info["ymux_version"] = host.hello?.ymuxVersion ?? NSNull()
        info["updated_at"] = host.updatedAt.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull()
        info["projects"] = view.projects.map { project in
            var item: Object = ["id": project.id, "name": project.name]
            if view.isProjectArchived(project.id) { item["archived"] = true }
            return item
        }
        info["models"] = view.availableModelChoices.map { ["provider": $0.provider.rawValue, "model": $0.model, "effort": $0.effort] as Object }
        info["default_model"] = view.defaultModelChoice.map { ["provider": $0.provider.rawValue, "model": $0.model, "effort": $0.effort] as Object } ?? NSNull()
        let goals = view.state.goals ?? []
        info["active_goals"] = goals.filter { $0.status == "active" }.count
        info["needs_you_goals"] = goals.filter { $0.status != "done" && view.phase(of: $0) == .needsYou }.count
        info["queued_commands"] = host.queue.count
        let queued = goals.filter { $0.ownerSetupError == Self.waitingToSend }
        if !queued.isEmpty { info["queued_goals"] = queued.map { ["goal_id": $0.id, "title": $0.title] as Object } }
        info["supports_user_goes_first"] = host.canStartGoalWithUserAction
        return info
    }

    static func hostGoals(_ host: RemoteHost, args: Object) -> Object {
        let view = host.view
        let goals = view.orderedGoals
        let goalID = string(args["goal_id"])
        func summary(_ goal: Goal) -> Object {
            var info: Object = ["goal_id": goal.id, "goal_link": goal.discussionLink, "title": goal.title, "status": goal.status, "phase": view.phase(of: goal).title,
                                "work_state": view.goalWorkState(goal).rawValue, "project_ids": goal.projectIDs ?? [],
                                "parent_goal_id": goal.parentGoalID ?? NSNull(), "needs_you": view.needsYouCount(goal),
                                "updated_at": ISO8601DateFormatter().string(from: goal.updatedAt)]
            if goal.ownerSetupError == Self.waitingToSend { info["queued"] = "Not on \(host.config.name) yet: created when this Mac reaches it" }
            else if let problem = goal.ownerSetupError { info["owner_setup_error"] = problem }
            return info
        }
        var result: Object = ["host_id": host.config.id, "name": host.config.name, "link": host.link == .connected ? "connected" : "offline (cached)"]
        guard goalID.isEmpty else {
            guard let goal = goals.first(where: { $0.id == goalID }) ?? view.state.goals?.first(where: { $0.id == goalID }) else {
                result["error"] = "\(host.config.name) has no goal \(goalID); it may have been removed, or a creation the host refused"
                return result
            }
            var info = summary(goal)
            info["description"] = goal.detail
            info["human_actions"] = goal.humanActions
            info["completion_evidence"] = goal.completionEvidence
            if let owner = view.goalOwner(goal) {
                info["lead"] = ["session_id": owner.id, "activity": owner.activity, "provider": owner.provider.rawValue,
                                "model": owner.modelChoice?.model ?? "provider default", "effort": owner.modelChoice?.effort ?? "provider default"] as Object
            }
            // Current entries, as ymux_read_goal lists them (#316).
            info["artifacts"] = (goal.artifacts ?? []).filter { !$0.isFinished }.map { ["title": $0.title, "url": $0.url] as Object }
            info["finished_artifact_count"] = (goal.artifacts ?? []).filter(\.isFinished).count
            let entries = (goal.ledgerEntries ?? []).filter { $0.deletedAt == nil }.suffix(10)
            info["recent_discussion"] = entries.map { entry -> Object in
                ["author": entry.author, "kind": entry.kind, "at": ISO8601DateFormatter().string(from: entry.createdAt),
                 "text": entry.body.count > 1500 ? String(entry.body.prefix(1500)) + "…" : entry.body]
            }
            result["goal"] = info
            return result
        }
        let status = string(args["status"]).isEmpty ? "active" : string(args["status"])
        let query = string(args["query"]).lowercased()
        let pending = (view.state.goals ?? []).filter { goal in goal.ownerSetupError == Self.waitingToSend && !goals.contains { $0.id == goal.id } }
        let matching = (pending + goals).filter { goal in
            (status == "all" || view.goalViewStatus(goal) == status || goal.status == status) && (query.isEmpty || goal.title.lowercased().contains(query))
        }
        result["goals"] = matching.prefix(100).map(summary)
        if matching.count > 100 { result["not_listed"] = matching.count - 100 }
        return result
    }
}

extension Coordinator {
    /// A Codex goal manager whose conversation started before #282 keeps its old tool list.
    static func remoteHostToolNote(_ session: Session) -> String {
        guard session.provider == .codex, (session.reviewToolRevision ?? 0) < remoteHostToolRevision else { return "" }
        return "\n\nThis conversation started before ymux could create goals on remote hosts, so ymux_list_hosts, ymux_create_host_goal and ymux_read_host_goals aren't available to you. If the user asks for a goal on a remote host, don't create it on this Mac instead: tell them they can create it in New goal by choosing the host, or type /clear in this conversation's terminal to start a fresh conversation that has the tools, and then ask again."
    }
    /// The same for a Codex goal manager from before #298's project archive.
    static func projectArchiveToolNote(_ session: Session) -> String {
        guard session.provider == .codex, (session.reviewToolRevision ?? 0) < projectArchiveToolRevision else { return "" }
        return "\n\nThis conversation started before ymux could archive projects, so ymux_set_project_archived and ymux_list_projects' include_archived aren't available to you. If the user asks to archive or unarchive a project, tell them they can do it on the project's page, or type /clear in this conversation's terminal to start a fresh conversation that has the tools."
    }
}
