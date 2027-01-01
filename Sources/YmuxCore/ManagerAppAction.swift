import Foundation
import CoreFoundation

/// Only the small outer tool travels with a conversation. These schemas belong to the host:
/// list sends summaries, describe sends one schema and run checks the very same fields.
@MainActor private struct AppAction {
    let name: String
    let category: String
    let summary: String
    let schema: Object
    let preconditions: String
    let safety: String
    let defaults: Object
    let alternatives: [[String]]

    init(_ name: String, _ category: String, _ summary: String, _ properties: Object, _ required: [String],
         _ preconditions: String, _ safety: String, defaults: Object = [:], oneOf: [[String]] = []) {
        self.name = name
        self.category = category
        self.summary = summary
        self.preconditions = preconditions
        self.safety = safety
        self.defaults = defaults
        var schema: Object = ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
        alternatives = oneOf
        if !oneOf.isEmpty {
            let keys = Set(oneOf.flatMap { $0 })
            schema["oneOf"] = oneOf.map { group -> Object in
                // A partial model triple alongside clear=true must also fail schema validation.
                let excluded = keys.subtracting(group)
                return ["required": group, "properties": Dictionary(uniqueKeysWithValues: excluded.map { ($0, false) })]
            }
        }
        self.schema = schema
    }

    var listing: Object { ["name": name, "category": category, "summary": summary] }
    var description: Object {
        var result = listing
        result["schema"] = schema
        result["preconditions"] = preconditions
        result["defaults"] = defaults
        result["safety"] = (name == "get_app_settings" ? "" : "Only at the user's explicit request. ") + safety
        return result
    }

    static let catalog: [AppAction] = {
        let id: Object = ["type": "string", "minLength": 1]
        let ids: Object = ["type": "array", "items": id, "minItems": 1]
        let flag: Object = ["type": "boolean"]
        let yes: Object = ["type": "boolean", "const": true]
        let provider: Object = ["type": "string", "enum": AgentProvider.allCases.map(\.rawValue)]
        let view: Object = ["type": "string", "enum": ["chat_ui", "terminal"]]
        let effort: Object = ["type": "string", "description": "Use the exact listed effort, including an empty string."]
        let model: Object = ["provider": provider, "model": id, "effort": effort]
        let triple = ["provider", "model", "effort"]
        let session: Object = ["session_id": id], goal: Object = ["goal_id": id]
        let preferences: Object = [
            "hibernate_idle_agents": flag, "notify_agent_posts": flag, "notify_only_requests": flag,
            "focused_pane_style": ["type": "string", "enum": FocusedPaneStyle.allCases.map(\.rawValue)],
            "fresh_lead_default": flag,
            "fresh_lead_threshold": ["type": "integer", "minimum": Goal.freshLeadThresholdRange.lowerBound, "maximum": Goal.freshLeadThresholdRange.upperBound]
        ]
        return [
            AppAction("switch_session_view", "session", "Switch Codex, Claude Code or Pi between Terminal and Chat UI.", [
                "view": view, "session_id": id, "session_ids": ids, "goal_id": id, "goal_ids": ids, "all_open_goals": yes,
                "providers": ["type": "array", "items": provider, "minItems": 1],
                "on_running": ["type": "string", "enum": ["skip", "interrupt"], "default": "skip"]
            ], ["view"], "Choose one selector. Goals select their own lead and workers. Open includes snoozed goals. Providers optionally narrow the selection.",
            "Keeps the conversation. Interrupt only if explicitly requested, as it can leave unfinished work. Check every result before retrying.",
            defaults: ["on_running": "skip", "providers": AgentProvider.allCases.map(\.rawValue)],
            oneOf: [["session_id"], ["session_ids"], ["goal_id"], ["goal_ids"], ["all_open_goals"]]),
            AppAction("change_session_model", "session", "Change an agent's provider, model and effort.",
                      model.merging(session) { $1 }, ["session_id"] + triple, "Use an enabled choice from ymux_list_models and a different session from the caller.",
                      "Can interrupt work. Provider changes hand the visible transcript to the new provider."),
            AppAction("hibernate_session", "session", "Hibernate Now for an idle agent.", session, ["session_id"],
                      "A connected agent eligible for manual hibernation.", "Checks for pending work before ending its process."),
            AppAction("resume_session", "session", "Wake a hibernated agent.", session, ["session_id"],
                      "A hibernated agent with an available provider.", "Starts its process again on the same conversation."),
            AppAction("archive_session", "session", "Archive an idle agent or standalone session.", session, ["session_id"],
                      "Settle work and requests first. A lead must have no open goals or live reports.", "Detaches the terminal and keeps history."),
            AppAction("unarchive_session", "session", "Unarchive a saved session.", session, ["session_id"],
                      "An archived agent with usable history.", "Does not reopen its goal or dispatch work."),
            AppAction("restart_goal_lead", "session", "Restart a goal's lead agent.", goal, ["goal_id"],
                      "The goal has a restartable lead.", "Uses Restart lead on the same conversation. Resolve pending input first."),
            AppAction("set_session_pinned", "session", "Pin or unpin an agent on a goal's canvas.",
                      ["goal_id": id, "session_id": id, "pinned": flag], ["goal_id", "session_id", "pinned"],
                      "Choose an agent on that canvas.", "Pinning replaces the previous pin. Unpinning leaves another agent's pin alone."),
            AppAction("get_app_settings", "settings", "Read view defaults, models and safe host preferences.", [:], [],
                      "Reads this host's settings.", "Read-only. Excludes credentials, paths and approval rules."),
            AppAction("set_provider_default_view", "settings", "Choose Terminal or Chat UI for new agents.",
                      ["provider": ["type": "string", "enum": AgentProvider.allCases.filter(\.canUsePanel).map(\.rawValue)], "view": view],
                      ["provider", "view"], "Codex, Claude Code or Pi.", "Existing sessions keep their view."),
            AppAction("set_default_model", "settings", "Set or clear the app's default model.",
                      model.merging(["clear": yes]) { $1 }, [], "Pass the enabled provider, model and effort together, or clear=true alone.",
                      "Clearing restores automatic selection.", oneOf: [triple, ["clear"]]),
            AppAction("set_model_allowed", "settings", "Enable or disable a model or effort in Settings.",
                      model.merging(["allowed": flag, "host_id": id]) { $1 }, ["provider", "model", "allowed"],
                      "Choose a listed model. Use host_id only for a host-only model.",
                      "Disabling a choice clears a matching app default and may affect scheduled work.",
                      defaults: ["effort": "all listed efforts", "host_id": "local"]),
            AppAction("refresh_model_capabilities", "settings", "Refresh model catalogs on this and connected hosts.", [:], [],
                      "Offline hosts are skipped.", "Runs provider discovery. No installation or update."),
            AppAction("set_app_preference", "settings", "Change one idle, notification, focused pane or fresh lead preference.",
                      preferences, [], "Pass exactly one preference. Focused pane requires the Mac app.",
                      "Fresh lead defaults and token thresholds apply to new background goals only.",
                      oneOf: preferences.keys.sorted().map { [$0] }),
            AppAction("close_goal", "goal", "Mark a goal done, including a top-level goal.",
                      ["goal_id": id, "stop_agents": ["type": "boolean", "default": false]], ["goal_id"],
                      "An open goal whose required descendants are done.",
                      "Carries out the user's Mark done decision. Closing cancels local tasks. Stop agents only if explicitly requested, as interruption can leave unfinished work.",
                      defaults: ["stop_agents": false]),
            AppAction("reopen_goal", "goal", "Reopen a completed goal.", goal, ["goal_id"],
                      "A done goal with no done ancestor.", "May restore its lead and queue a review."),
            AppAction("snooze_goal", "goal", "Snooze a goal until a future time.",
                      ["goal_id": id, "until": ["type": "string", "format": "date-time", "description": "Future ISO-8601 timestamp with timezone."]],
                      ["goal_id", "until"], "An active or snoozed goal.", "Suspends new goal work until it resumes."),
            AppAction("unsnooze_goal", "goal", "Resume a snoozed goal now.", goal, ["goal_id"],
                      "A snoozed goal.", "May queue a review."),
            AppAction("set_goal_background", "goal", "Move a top-level goal into or out of the background.",
                      ["goal_id": id, "background": flag], ["goal_id", "background"],
                      "An open top-level goal.", "A background lead may close its own goal. Never use this to bypass user review.")
        ]
    }()

    func validate(_ args: Object) throws {
        let properties = object(schema["properties"])
        for (key, value) in args {
            guard let field = properties[key] as? Object else { throw YmuxError.message("Unknown \(name) argument: \(key)") }
            guard Self.accepts(value, field) else { throw YmuxError.message("Invalid \(key) for \(name). Expected \(jsonText(field))") }
        }
        for key in schema["required"] as? [String] ?? [] where args[key] == nil { throw YmuxError.message("Missing \(key) for \(name)") }
        if !alternatives.isEmpty {
            let groups = alternatives
            let supplied = Set(args.keys).intersection(groups.flatMap { $0 })
            guard groups.contains(where: { Set($0) == supplied }) else {
                throw YmuxError.message("Choose exactly one of " + groups.map { $0.joined(separator: " + ") }.joined(separator: ", "))
            }
        }
    }

    private static func accepts(_ value: Any, _ field: Object) -> Bool {
        switch string(field["type"]) {
        case "string":
            guard let text = value as? String, text.count >= (field["minLength"] as? Int ?? 0) else { return false }
            return (field["enum"] as? [String])?.contains(text) ?? true
        case "array":
            guard let list = value as? [Any], !list.isEmpty else { return false }
            return list.allSatisfy { accepts($0, object(field["items"])) }
        case "boolean":
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            return field["const"] == nil || number.boolValue
        case "integer":
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let integer = value as? Int else { return false }
            return integer >= (field["minimum"] as? Int ?? Int.min) && integer <= (field["maximum"] as? Int ?? Int.max)
        default: return false
        }
    }
}

extension Coordinator {
    static let appActionToolName = "ymux_app_action"
    static let appActionDenied = "App actions require the top-level goal manager."

    func appAction(caller: Session, arguments: Object) async throws -> Object {
        // Persistence before dispatch can yield. Check the live binding again.
        guard caller.isGoalManager, !caller.isStandalone, let live = view.session(caller.id),
              live.isGoalManager, live.threadID == caller.threadID, !live.isStandalone else { throw YmuxError.message(Self.appActionDenied) }
        let operation = string(arguments["operation"])
        if operation == "list" {
            guard arguments.keys.allSatisfy({ ["operation", "category", "query"].contains($0) && arguments[$0] is String }) else {
                throw YmuxError.message("list takes only optional category and query strings")
            }
            let category = string(arguments["category"]).lowercased(), query = string(arguments["query"]).lowercased()
            return ["actions": AppAction.catalog.filter {
                (category.isEmpty || $0.category == category) && (query.isEmpty || "\($0.name) \($0.category) \($0.summary)".lowercased().contains(query))
            }.map(\.listing)]
        }
        guard operation == "describe" || operation == "run" else { throw YmuxError.message("Choose list, describe or run") }
        guard let action = AppAction.catalog.first(where: { $0.name == string(arguments["action"]) }) else {
            throw YmuxError.message("Unknown app action. Use list to discover available names.")
        }
        if operation == "describe" {
            guard arguments.count == 2 else { throw YmuxError.message("describe takes just action") }
            return action.description
        }
        guard let args = arguments["args"] as? Object, arguments.count == 3 else { throw YmuxError.message("run takes action and an args object") }
        try action.validate(args)
        switch action.category {
        case "session": return try await sessionAction(action.name, args, caller: caller)
        case "settings": return try await settingsAction(action.name, args)
        default: return try goalAction(action.name, args)
        }
    }
}
