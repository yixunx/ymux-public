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
        result["safety"] = (name == "get_app_settings" || name.hasPrefix("list_") ? "" : "Only at the user's explicit request. ") + safety
        return result
    }

    static let catalog: [AppAction] = {
        let id: Object = ["type": "string", "minLength": 1]
        let ids: Object = ["type": "array", "items": id, "minItems": 1]
        let flag: Object = ["type": "boolean"]
        let revision: Object = ["type": "integer", "minimum": 0]
        let yes: Object = ["type": "boolean", "const": true]
        let provider: Object = ["type": "string", "enum": AgentProvider.allCases.map(\.rawValue)]
        let view: Object = ["type": "string", "enum": ["chat_ui", "terminal"]]
        let effort: Object = ["type": "string", "description": "Use the exact listed effort, including an empty string."]
        let model: Object = ["provider": provider, "model": id, "effort": effort]
        let triple = ["provider", "model", "effort"]
        let session: Object = ["session_id": id], goal: Object = ["goal_id": id]
        let preferences: Object = [
            "show_usage_limits": flag, "phone_keep_awake": flag,
            "hibernate_idle_agents": flag, "notify_agent_posts": flag, "notify_only_requests": flag,
            "focused_pane_style": ["type": "string", "enum": FocusedPaneStyle.allCases.map(\.rawValue)],
            "fresh_lead_default": flag,
            "fresh_lead_threshold": ["type": "integer", "minimum": Goal.freshLeadThresholdRange.lowerBound, "maximum": Goal.freshLeadThresholdRange.upperBound]
        ]
        return [
            AppAction("list_conversations", "conversation", "List open Goal Manager and quick chat conversations.", [:], [],
                      "Returns session IDs, display names and projects.", "Read-only. No transcripts."),
            AppAction("new_manager_conversation", "conversation", "Start a blank Goal Manager conversation.", [:], [],
                      "Reuses an empty conversation when possible.", "May change the most recently used manager. Sends no prompt."),
            AppAction("new_quick_chat", "conversation", "Create a quick chat in a catalog project.", ["project_id": id], [],
                      "Omit project_id for the configured quick chat project.", "May unarchive the project and remember it as default. Reuses empty chats."),
            AppAction("rename_conversation", "conversation", "Rename an open Goal Manager or quick chat conversation.",
                      ["session_id": id, "name": id], ["session_id", "name"], "Use list_conversations.", "Only changes its display name."),
            AppAction("list_past_sessions", "conversation", "List saved Goal Manager or quick chat sessions, newest first.",
                      ["kind": ["type": "string", "enum": SessionDiscussionKind.allCases.map(\.rawValue)], "after_id": id, "query": id], ["kind"],
                      "Optional title filter. Pass next_id as after_id for the next 30.", "Read-only metadata. Titles may contain the first line of a user message. No message bodies or attachments."),
            AppAction("mark_session_read", "session", "Mark an agent's messages as read.", session, ["session_id"],
                      "Choose a live session.", "Clears its unread mark without answering requests."),
            AppAction("refresh_session", "session", "Refresh an agent's status.", session, ["session_id"],
                      "Choose an active session with an available provider.", "May reconnect the agent. Returns no transcript."),
            AppAction("reload_session_feed", "session", "Reload the conversation feed of an agent panel.", session, ["session_id"],
                      "Choose an active agent panel.", "Returns no transcript."),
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
            AppAction("get_app_settings", "settings", "Read usage limits, view defaults, models, appearance and safe host preferences.", [:], [],
                      "Includes connected hosts’ cached usage settings, and appearance when running on Mac.", "Read-only. Excludes credentials, paths and approval rules."),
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
            AppAction("refresh_model_capabilities", "settings", "Refresh model catalogs on this and connected hosts.", ["host_id": id], [],
                      "Omit host_id for all hosts, or target one connected remote host from ymux_list_hosts.", "Runs provider discovery. No installation or update."),
            AppAction("set_usage_toolbar_limit", "settings", "Pin one of the usage limits in the Mac sidebar toolbar or show the lowest remaining.",
                      ["lowest": yes, "provider": ["type": "string", "enum": UsageMonitor.providers.map(\.rawValue)],
                       "label": id, "group": id, "host_id": id], [],
                      "Mac app only. Pass lowest=true alone or match a window in get_app_settings usage_limits, including its group if present. Omit host_id for this Mac.",
                      "Changes only the toolbar display. Read appearance.usage_toolbar_limit for the saved choice.",
                      defaults: ["host_id": "local"], oneOf: [["lowest"], ["provider", "label"], ["provider", "label", "group"],
                                                             ["provider", "label", "host_id"], ["provider", "label", "group", "host_id"]]),
            AppAction("refresh_usage_limits", "settings", "Refresh usage limits on this host or one connected remote host.", ["host_id": id], [],
                      "Enable show_usage_limits first. Omit host_id for this host.",
                      "Requests a check subject to cooldowns and backoff. Read the latest cache with get_app_settings."),
            AppAction("set_app_preference", "settings", "Show usage limits (show_usage_limits) or change idle, notification, focused pane, phone keep awake or fresh lead preferences.",
                      preferences.merging(["host_id": id]) { $1 }, [],
                      "Pass one preference. Only show_usage_limits accepts a connected remote host_id. Omit it for this host. Focused pane requires the Mac app. phone_keep_awake requires phone access already on and applies on AC power.",
                      "Usage tracking starts provider probes. Fresh lead defaults and token thresholds apply to new background goals only.",
                      oneOf: preferences.keys.sorted().map { [$0] } + [["show_usage_limits", "host_id"]]),
            AppAction("list_shortcuts", "shortcut", "List Mac keyboard shortcuts, optionally searching by name.", ["query": id], [],
                      "Mac app only. Only rows with an action are editable.", "Read-only."),
            AppAction("set_shortcut", "shortcut", "Set, clear or reset one in-app keyboard shortcut.",
                      ["action": id, "keys": id, "clear": yes, "reset": yes], ["action"],
                      "Use an action from list_shortcuts and keys like shift+cmd+j, clear=true or reset=true.",
                      "Mac app only. Conflicts are rejected. Cannot change the global hotkey.", oneOf: [["keys"], ["clear"], ["reset"]]),
            AppAction("set_appearance", "settings", "Set Mac theme, app icon, font size, discussion width, sidebar grouping, visibility or review layout.",
                      MacAppearance.fields, [], "Choose one Mac preference. Use get_app_settings for theme IDs.",
                      "Affects this Mac only. Discussion maximum width is in steps of 20 points.",
                      oneOf: MacAppearance.fields.keys.sorted().map { [$0] }),
            AppAction("list_project_settings", "project", "Read the Goal Manager home, quick chat project and Tidy Up Projects suggestions.",
                      [:], [], "Catalog project IDs from this host.", "Read-only. Use ymux_set_project_archived for user-selected projects."),
            AppAction("set_manager_home", "project", "Choose or clear the Goal Manager home project.",
                      ["project_id": id, "clear": yes], [], "Choose a catalog project or clear=true.",
                      "Changes the default home. Existing agents keep their workspace.", oneOf: [["project_id"], ["clear"]]),
            AppAction("reset_project_icon", "project", "Restore a project's automatic icon.", ["project_id": id], ["project_id"],
                      "Choose a catalog project.", "Stops overriding the suggested icon."),
            AppAction("list_goal_groups", "sidebar", "List sidebar groups (including Starred) in order, with local and remote members.", [:], [],
                      "Members are direct assignments. Subgoals can inherit their parent's group.", "Read-only."),
            AppAction("create_goal_group", "sidebar", "Create a sidebar group.", ["name": id], ["name"],
                      "Choose a unique group name.", "Adds an empty group."),
            AppAction("rename_goal_group", "sidebar", "Rename a sidebar group.", ["group_id": id, "name": id], ["group_id", "name"],
                      "Use list_goal_groups and a unique name.", "Keeps all members."),
            AppAction("move_goal_group", "sidebar", "Reorder a sidebar group before or after another.",
                      ["group_id": id, "relative_to": id, "after": flag], ["group_id", "relative_to", "after"],
                      "Choose two different group IDs from list_goal_groups.", "Only changes group order."),
            AppAction("delete_goal_group", "sidebar", "Dissolve a sidebar group and release its members.",
                      ["group_id": id], ["group_id"], "Choose an existing group from list_goal_groups.", "Removes only the grouping. All goals survive."),
            AppAction("set_goal_group_expanded", "sidebar", "Expand or collapse a Mac sidebar group.",
                      ["group_id": id, "expanded": flag], ["group_id", "expanded"],
                      "Choose an existing group. Visible when grouping by status.", "Changes the Mac's sidebar only."),
            AppAction("set_goal_group", "sidebar", "Move a goal to a sidebar group or clear its membership.",
                      ["goal_id": id, "group_id": id, "clear": yes, "host_id": id], ["goal_id"],
                      "Pass group_id or clear=true. For a remote goal supply its host_id. Omit host_id for a local goal.",
                      "Changes this host's sidebar only. Clearing can reveal an inherited group.", oneOf: [["group_id"], ["clear"]]),
            AppAction("set_review", "review", "Rename, hide, show, finish, reopen or mark a review read.",
                      ["guide_id": id, "name": id, "reset_name": yes, "hidden": flag, "done": flag, "mark_read": yes], ["guide_id"],
                      "Pass one change and a guide_id from ymux_read_goal.", "Changes the reviewer's view. Done clears unread marks. No comments are sent.",
                      oneOf: [["name"], ["reset_name"], ["hidden"], ["done"], ["mark_read"]]),
            AppAction("reorder_reviews", "review", "Reorder guided reviews, including for delegated goals.",
                      ["goal_id": id, "guide_ids": ids, "expected_order": ids], ["goal_id", "guide_ids", "expected_order"],
                      "Pass every current guide ID in both arrays, including hidden and done reviews.", "Rejects stale order or membership."),
            AppAction("set_goal_projects", "goal", "Change a goal's catalog projects, including delegated goals.",
                      ["goal_id": id, "expected_revision": revision, "project_ids": ids, "clear": yes], ["goal_id", "expected_revision"],
                      "Use the latest revision. Choose catalog IDs with primary first, or clear=true for automatic routing.",
                      "May unarchive projects. Changing the primary can replace the lead after its turn settles.", oneOf: [["project_ids"], ["clear"]]),
            AppAction("set_artifact", "goal", "Pin, unpin, finish, unfinish or edit a goal artifact.",
                      ["goal_id": id, "expected_revision": revision, "artifact": id, "pinned": flag, "finished": flag,
                       "title": id, "link": id, "description": ["type": "string"]], ["goal_id", "expected_revision", "artifact"],
                      "Use the URL, worktree path, app path or app ID and latest goal revision. For Edit supply title, link and description together. For an app keep its path or ID as link.",
                      "Edits the list entry only. Does not move or remove files.", oneOf: [["pinned"], ["finished"], ["title", "link", "description"]]),
            AppAction("rename_goal", "goal", "Rename a goal, including a delegated goal.",
                      ["goal_id": id, "title": id, "expected_revision": revision], ["goal_id", "title", "expected_revision"],
                      "Use the latest revision from ymux_read_goal.", "Records the new title in the discussion."),
            AppAction("request_goal_update", "goal", "Ask the lead of an active goal for an update.", goal, ["goal_id"],
                      "Choose an active goal.", "Queues a review and may start a lead."),
            AppAction("mark_goal_read", "goal", "Mark goal discussion updates as read.", goal, ["goal_id"],
                      "Choose a local goal.", "Leaves review marks and requests alone."),
            AppAction("poll_watch", "goal", "Poll a built-in PR or issue watch now.", ["goal_id": id, "check_id": id], ["goal_id", "check_id"],
                      "Use the id of an active external check from ymux_read_goal.", "May wake a lead. Script triggers are excluded."),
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
            if let step = field["multipleOf"] as? Int, !integer.isMultiple(of: step) { return false }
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
        case "conversation": return try await conversationAction(action.name, args)
        case "project": return try projectAction(action.name, args)
        case "review": return try managerReviewAction(action.name, args)
        case "sidebar": return try sidebarAction(action.name, args)
        case "session": return try await sessionAction(action.name, args, caller: caller)
        case "shortcut": return try shortcutAction(action.name, args)
        case "settings": return try await settingsAction(action.name, args)
        default: return try goalAction(action.name, args)
        }
    }
}
