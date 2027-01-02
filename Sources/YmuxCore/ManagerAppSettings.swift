import Foundation
import YmuxProtocol

/// Shared with the Mac's @AppStorage. The host supplies the store, so ymuxd never edits a client's appearance.
public enum FocusedPaneStyle: String, CaseIterable, Sendable {
    case headerTint, outline, off
    public static let key = "focusedPaneStyle"
    public static let legacyKey = "highlightFocusedPane"

    @discardableResult public static func preference(_ newValue: Self?, in store: UserDefaults) -> Self {
        if let newValue {
            store.set(newValue.rawValue, forKey: key)
            store.set(newValue == .outline, forKey: legacyKey)
            return newValue
        }
        if store.object(forKey: key) == nil && store.bool(forKey: legacyKey) {
            store.set(Self.outline.rawValue, forKey: key)
        }
        return store.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .headerTint
    }
}

extension Coordinator {
    private var appSettings: Object {
        let settings = state.settings
        var views: Object = [:], models: [Object] = []
        for provider in AgentProvider.allCases {
            views[provider.rawValue] = provider.usesNativeFeed || settings.opensInPanel(provider) ? "chat_ui" : "terminal"
            for row in modelSettingsRows(provider: provider) {
                var entry: Object = ["provider": provider.rawValue, "model": row.capability.model, "efforts": row.capability.efforts]
                if let host = row.hostID {
                    entry["host_id"] = host
                    let allowed = settings.remoteChoices(provider, host: host)
                    entry["enabled_efforts"] = row.capability.choices.filter(allowed.contains).map(\.effort)
                }
                models.append(entry)
            }
        }
        var result: Object = [
            "show_usage_limits": usageLimits != nil,
            "remote_hosts": (remoteHosts?() ?? []).filter { $0.link == .connected }.map { host -> Object in
                var item: Object = ["host_id": host.config.id, "name": host.config.name,
                                    "supports_usage_limits": host.hello?.supports(.usageLimits) == true]
                if host.hello?.supports(.usageLimits) == true {
                    let limits = host.status.value.usageLimits
                    item["show_usage_limits"] = limits != nil
                    item["usage_limits"] = limits?.agentFields(includeErrorDetails: false)
                }
                return item
            },
            "provider_default_views": views, "model_catalog": models, "enabled_models": Self.groupedModels(availableModelChoices),
            "default_model": settings.defaultModel.map(Self.modelTriple) as Any? ?? NSNull(),
            "hibernate_idle_agents": settings.hibernatesIdleAgents,
            "focused_pane_style": focusedPanePreference?(nil).rawValue as Any? ?? NSNull(),
            "fresh_lead_default": settings.backgroundFreshLeadDefault ?? true,
            "fresh_lead_threshold": settings.newBackgroundGoalThreshold,
            "notify_agent_posts": settings.notifiesAgentPosts, "notify_only_requests": settings.notifiesOnlyRequests
        ]
        result["usage_limits"] = usageLimits?.agentFields(includeErrorDetails: false)
        result["phone_keep_awake"] = phoneKeepAwake?(nil)
        result["appearance"] = macAppearance?.values(settings)
        return result
    }

    func connectedHost(_ id: String) throws -> RemoteHost {
        guard let remoteHosts else { throw YmuxError.message("Remote hosts are unavailable on this host") }
        guard let host = remoteHosts().first(where: { $0.config.id == id }) else { throw YmuxError.message("Unknown remote host. Check ymux_list_hosts.") }
        guard host.link == .connected else { throw YmuxError.message("Remote host is offline. No command was queued.") }
        return host
    }

    private func usageHost(_ id: String) throws -> RemoteHost {
        let host = try connectedHost(id)
        guard host.hello?.supports(.usageLimits) == true else { throw YmuxError.message("Update the remote host to support usage limits") }
        return host
    }

    private func usageAction(hostID: String?, enabled: Bool?) async throws -> Object {
        if let hostID {
            let host = try usageHost(hostID)
            // HostService checks the authoritative setting on refresh. A preceding set
            // may already have succeeded while the workspace event is still in transit.
            do {
                if let enabled { try await host.client.setUsageLimits(enabled) }
                else { try await host.client.refreshUsageLimits() }
            } catch let failure as HostAPI.Failure where enabled == nil && failure.code == HostAPI.ErrorCode.rejected.rawValue {
                throw YmuxError.message("Remote refresh rejected. Check that show_usage_limits is on.")
            } catch {
                throw YmuxError.message("Remote usage request failed. Check the connection and show_usage_limits before retrying.")
            }
        } else if let enabled {
            setUsageLimits(enabled)
        } else {
            guard usageLimits != nil else { throw YmuxError.message("Usage limits are off. Enable show_usage_limits first.") }
            refreshUsageLimits()
        }
        var result: Object = ["host_id": hostID ?? "local", "status": enabled == nil ? "refresh_requested" : "updated"]
        result["show_usage_limits"] = enabled
        return result
    }

    func settingsAction(_ name: String, _ args: Object) async throws -> Object {
        let provider = AgentProvider(rawValue: string(args["provider"]))
        switch name {
        case "get_app_settings": return appSettings
        case "set_usage_toolbar_limit":
            guard let macAppearance else { throw YmuxError.message("The usage toolbar requires the Mac app") }
            if args["lowest"] as? Bool == true {
                macAppearance.setUsageToolbar(nil)
            } else {
                let id = args["host_id"] as? String ?? "local"
                let limits = id == "local" ? usageLimits : try usageHost(id).status.value.usageLimits
                guard let limits else { throw YmuxError.message("Enable show_usage_limits on the selected host first.") }
                let pin = UsageToolbarSelection(hostID: id == "local" ? nil : id, provider: string(args["provider"]),
                                                group: args["group"] as? String, label: string(args["label"]))
                guard limits.providers.contains(where: { pin.window(in: $0) != nil }) else {
                    throw YmuxError.message("Choose a reported usage window from get_app_settings, including its group if present.")
                }
                macAppearance.setUsageToolbar(pin)
            }
        case "refresh_usage_limits":
            return try await usageAction(hostID: args["host_id"] as? String, enabled: nil)
        case "set_appearance":
            guard let macAppearance else { throw YmuxError.message("Appearance requires the Mac app") }
            try macAppearance.apply(args, model: self)
            // WebKit may still be preparing the selected theme.
            if args["theme"] != nil { return ["status": "requested", "applied": args] }
        case "refresh_model_capabilities":
            if let id = args["host_id"] as? String {
                let result = try await connectedHost(id).refreshModels()
                return ["results": [["host_id": id, "status": String(describing: result.outcome)]]]
            }
            // Discovery messages can contain CLI output. Report per-host outcomes only.
            var results = await refreshModelCapabilities().map { ["host_id": $0.id, "status": String(describing: $0.outcome)] }
            if !results.contains(where: { $0["host_id"] == "local" }) {
                results.insert(["host_id": "local", "status": "refreshed"], at: 0)
            }
            return ["results": results]
        case "set_provider_default_view":
            guard let provider, provider.canUsePanel else { throw YmuxError.message("Choose Codex, Claude Code or Pi") }
            state.settings.setOpensInPanel(provider, string(args["view"]) == "chat_ui")
        case "set_default_model":
            state.settings.defaultModel = args["clear"] as? Bool == true ? nil : try requestedModel(args)
        case "set_model_allowed":
            guard let provider, let row = modelSettingsRows(provider: provider).first(where: {
                $0.hostID == args["host_id"] as? String && $0.capability.model == string(args["model"])
            }) else { throw YmuxError.message("Choose a model and host from get_app_settings") }
            let effort = args["effort"] as? String
            let choice = row.capability.choices.first { $0.effort == effort }
            guard effort == nil || choice != nil else { throw YmuxError.message("Choose a listed effort for this model") }
            setModelAllowed(row, enabled: args["allowed"] as? Bool == true, choice: choice)
        case "set_app_preference":
            if let enabled = args["show_usage_limits"] as? Bool {
                return try await usageAction(hostID: args["host_id"] as? String, enabled: enabled)
            }
            if let enabled = args["phone_keep_awake"] as? Bool {
                guard phoneKeepAwake?(enabled) != nil else { throw YmuxError.message("Requires the Mac app with phone access already enabled") }
            } else if let enabled = args["hibernate_idle_agents"] as? Bool { state.settings.hibernateIdleAgents = enabled }
            else if let enabled = args["notify_agent_posts"] as? Bool { state.settings.notifyAgentPosts = enabled }
            else if let enabled = args["notify_only_requests"] as? Bool { state.settings.notifyOnlyRequests = enabled }
            else if let enabled = args["fresh_lead_default"] as? Bool { state.settings.backgroundFreshLeadDefault = enabled }
            else if let tokens = args["fresh_lead_threshold"] as? Int { try setBackgroundFreshLeadThreshold(tokens) }
            else if let style = FocusedPaneStyle(rawValue: string(args["focused_pane_style"])), let focusedPanePreference {
                _ = focusedPanePreference(style)
            } else { throw YmuxError.message("The focused pane preference is available only in the Mac app") }
        default: throw YmuxError.message("Unknown settings action")
        }
        // executeTool persists the settings and the receipt together.
        return ["status": "updated", "applied": args]
    }

    func goalAction(_ name: String, _ args: Object) throws -> Object {
        let id = string(args["goal_id"])
        guard let goal = view.goal(id) else { throw YmuxError.message("Unknown goal") }
        var result: Object = ["goal_id": id]
        switch name {
        case "set_goal_projects", "set_artifact", "rename_goal":
            guard let revision = args["expected_revision"] as? Int else { throw YmuxError.message("Missing revision") }
            if name == "set_goal_projects" {
                try setGoalProjects(id, projectIDs: args["project_ids"] as? [String] ?? [], expectedRevision: revision)
            } else if name == "set_artifact" {
                guard let item = goal.artifacts?.first(where: { $0.isNamed(by: string(args["artifact"])) }) else {
                    throw YmuxError.message("Choose an artifact from this goal")
                }
                if let pinned = args["pinned"] as? Bool {
                    try setGoalArtifactPinned(id, artifactID: item.id, pinned: pinned, expectedRevision: revision)
                } else if let finished = args["finished"] as? Bool {
                    try setGoalArtifactsFinished(id, artifactIDs: [item.id], finished: finished, expectedRevision: revision)
                } else {
                    try editGoalArtifact(id, artifactID: item.id, title: string(args["title"]), link: string(args["link"]),
                                         detail: string(args["description"]), expectedRevision: revision)
                }
            } else {
                try renameGoal(id, title: string(args["title"]), expectedRevision: revision)
            }
            result["revision"] = view.goal(id)?.revision
        case "request_goal_update":
            guard goal.status == "active" else { throw YmuxError.message("Choose an active goal") }
            try requestGoalReview(id)
        case "mark_goal_read":
            markGoalUpdatesSeen(id)
        case "poll_watch":
            guard goal.status == "active", goalIsEffectivelyActive(goal),
                  let check = goal.checks.first(where: { $0.id == string(args["check_id"]) }),
                  check.scriptTrigger == nil, check.prWatch?.pullRequest != nil || check.issueWatch?.repository != nil else {
                throw YmuxError.message("Choose an active built-in PR or issue watch")
            }
            pollPullRequestWatchNow(goalID: id, checkID: check.id)
            result["poll_requested"] = true
        case "close_goal":
            guard goal.status != "done" else { throw YmuxError.message("Goal is already done") }
            result["stopping_agents"] = try markGoalDone(id, stopAgents: args["stop_agents"] as? Bool == true)
        case "reopen_goal", "unsnooze_goal":
            let expected = name == "reopen_goal" ? "done" : "snoozed"
            guard goal.status == expected else { throw YmuxError.message("Choose a \(expected) goal") }
            try setGoalStatus(id, status: "active")
        case "snooze_goal":
            guard goal.status != "done" else { throw YmuxError.message("Reopen this goal before snoozing it") }
            let text = string(args["until"])
            guard let date = HostISO8601().date(from: text) ?? HostISO8601(fractional: true).date(from: text), date.isHostDate else {
                throw YmuxError.message("Use a future ISO-8601 time with timezone")
            }
            try setGoalStatus(id, status: "snoozed", until: date)
            result["until"] = text
        case "set_goal_background":
            let background = args["background"] as? Bool == true
            try setGoalBackground(id, background)
            result["background"] = background
        default: throw YmuxError.message("Unknown goal action")
        }
        result["status"] = view.goal(id)?.status
        return result
    }
}
