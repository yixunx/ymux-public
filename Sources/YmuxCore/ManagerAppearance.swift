import Foundation

/// Only the Mac app installs these hooks. UI and manager share the same preference
/// keys and the same live effects (terminal colors, Dock icon and key bindings).
@MainActor package struct MacAppearance {
    nonisolated package static let usageToolbar = "nextUsageToolbarSelection"
    nonisolated package static let grouping = "nextSidebarGrouping"
    nonisolated package static let snoozed = "nextShowSnoozed", done = "nextShowDone"
    nonisolated package static let background = "nextShowBackground", closedRuns = "nextShowClosedRuns"
    private static let visibility = ["show_snoozed": snoozed, "show_done": done,
                                     "show_background": background, "show_closed_runs": closedRuns]
    nonisolated package static let sections = "nextCollapsedSections"
    private let defaults: UserDefaults
    private let theme: (String, Coordinator) -> Void
    private let icon: (AppIconDesign, Coordinator) throws -> Void
    let shortcut: (ShortcutAction, KeyCombo?, Coordinator) -> Void

    package init(defaults: UserDefaults, theme: @escaping (String, Coordinator) -> Void,
                 icon: @escaping (AppIconDesign, Coordinator) throws -> Void,
                 shortcut: @escaping (ShortcutAction, KeyCombo?, Coordinator) -> Void) {
        self.defaults = defaults
        self.theme = theme
        self.icon = icon
        self.shortcut = shortcut
    }

    func groupExpanded(_ id: String, set expanded: Bool? = nil) -> Bool {
        let key = "group:" + id, stored = defaults.string(forKey: Self.sections) ?? ""
        guard let expanded else { return !SidebarSections.collapsed(stored).contains(key) }
        defaults.set(SidebarSections.setting(key, open: expanded, in: stored), forKey: Self.sections)
        return expanded
    }

    static var fields: Object {
        let size: Object = ["type": "integer", "minimum": 10, "maximum": 28]
        var result: Object = [
            "theme": ["type": "string", "minLength": 1],
            "app_icon": ["type": "string", "enum": AppIconDesign.allCases.map(\.rawValue)],
            "discussion_font_size": size, "terminal_font_size": size,
            "discussion_max_width": ["type": "integer", "minimum": 480, "maximum": 1600, "multipleOf": 20],
            "sidebar_grouping": ["type": "string", "enum": ["project", "status"]],
            "review_side_by_side": ["type": "boolean"]
        ]
        for key in visibility.keys { result[key] = ["type": "boolean"] }
        return result
    }

    func setUsageToolbar(_ selection: UsageToolbarSelection?) {
        defaults.set(selection?.stored ?? "", forKey: Self.usageToolbar)
    }

    func values(_ settings: Settings) -> Object {
        var result: Object = [
            "theme": settings.workspaceTheme.id,
            "themes": settings.workspaceThemes.map { ["id": $0.id, "title": $0.title] },
            "app_icon": settings.appIconDesign.rawValue,
            "discussion_font_size": settings.discussionTextSize, "terminal_font_size": settings.terminalTextSize,
            "discussion_max_width": settings.discussionWidth, "review_side_by_side": settings.reviewsSideBySide,
            "sidebar_grouping": defaults.string(forKey: Self.grouping) ?? "status"
        ]
        if let pin = UsageToolbarSelection.read(defaults.string(forKey: Self.usageToolbar)) {
            var fields: Object = ["host_id": pin.hostID ?? "local", "provider": pin.provider, "label": pin.label]
            fields["group"] = pin.group
            result["usage_toolbar_limit"] = fields
        } else { result["usage_toolbar_limit"] = NSNull() }
        for (key, preference) in Self.visibility { result[key] = defaults.bool(forKey: preference) }
        return result
    }

    func apply(_ args: Object, model: Coordinator) throws {
        if let id = args["theme"] as? String {
            guard model.state.settings.workspaceThemes.contains(where: { $0.id == id }) else {
                throw YmuxError.message("Choose a theme ID from get_app_settings")
            }
            theme(id, model)
        } else if let design = AppIconDesign(rawValue: string(args["app_icon"])) {
            try icon(design, model)
        } else if let size = args["discussion_font_size"] as? Int {
            model.state.settings.discussionFontSize = Double(size)
        } else if let size = args["terminal_font_size"] as? Int {
            model.state.settings.terminalFontSize = Double(size)
        } else if let width = args["discussion_max_width"] as? Int {
            model.state.settings.discussionMaxWidth = Double(width)
        } else if let on = args["review_side_by_side"] as? Bool {
            model.state.settings.reviewSideBySide = on
        } else if let grouping = args["sidebar_grouping"] as? String {
            defaults.set(grouping, forKey: Self.grouping)
        } else if let key = args.keys.first, let preference = Self.visibility[key], let on = args[key] as? Bool {
            defaults.set(on, forKey: preference)
        } else { throw YmuxError.message("Unknown appearance preference") }
    }
}

package enum SidebarSections {
    package static func collapsed(_ stored: String) -> [String] { stored.split(separator: "\n").map(String.init) }
    package static func setting(_ key: String, open: Bool, in stored: String) -> String {
        (collapsed(stored).filter { $0 != key } + (open ? [] : [key])).joined(separator: "\n")
    }
}

extension Coordinator {
    func shortcutAction(_ name: String, _ args: Object) throws -> Object {
        guard let macAppearance else { throw YmuxError.message("Keyboard shortcuts require the Mac app") }
        if name == "list_shortcuts" {
            let rows = ShortcutRow.matching(.text(string(args["query"])), in: ShortcutRow.all(state.settings))
            return ["shortcuts": rows.map { row -> Object in
                var result: Object = ["title": row.title, "keys": row.combos.map(\.text), "scope": row.scope.rawValue]
                if case .action(let action) = row.target {
                    result["action"] = action.rawValue
                    result["default"] = action.defaultCombo?.text
                }
                return result
            }]
        }
        guard let action = ShortcutAction(rawValue: string(args["action"])) else { throw YmuxError.message("Choose an action from list_shortcuts") }
        var combo: KeyCombo?
        if let keys = args["keys"] as? String {
            guard let parsed = KeyCombo(keys) else { throw YmuxError.message("Invalid key combination") }
            if let problem = action.problem(with: parsed) { throw YmuxError.message(problem) }
            combo = parsed
        } else if args["reset"] as? Bool == true { combo = action.defaultCombo }
        if let combo, !state.settings.shortcutConflicts(combo, for: .action(action)).isEmpty {
            throw YmuxError.message("Shortcut already in use. Choose a different combination.")
        }
        macAppearance.shortcut(action, combo, self)
        return ["status": "updated", "applied": args]
    }
}
