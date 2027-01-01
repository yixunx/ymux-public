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
        return [
            "provider_default_views": views, "model_catalog": models, "enabled_models": Self.groupedModels(availableModelChoices),
            "default_model": settings.defaultModel.map(Self.modelTriple) as Any? ?? NSNull(),
            "hibernate_idle_agents": settings.hibernatesIdleAgents,
            "focused_pane_style": focusedPanePreference?(nil).rawValue as Any? ?? NSNull(),
            "fresh_lead_default": settings.backgroundFreshLeadDefault ?? true,
            "fresh_lead_threshold": settings.newBackgroundGoalThreshold,
            "notify_agent_posts": settings.notifiesAgentPosts, "notify_only_requests": settings.notifiesOnlyRequests
        ]
    }

    func settingsAction(_ name: String, _ args: Object) async throws -> Object {
        let provider = AgentProvider(rawValue: string(args["provider"]))
        switch name {
        case "get_app_settings": return appSettings
        case "refresh_model_capabilities":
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
            if let enabled = args["hibernate_idle_agents"] as? Bool { state.settings.hibernateIdleAgents = enabled }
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
