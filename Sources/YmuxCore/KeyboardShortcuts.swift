import Foundation

/// When a shortcut works. Two actions may share keys only when they can't both be available.
public enum ShortcutScope: String, Sendable, CaseIterable {
    case anyApp, everywhere, outsideInbox, inbox, managerPage, otherWindows, newGoalPage, sidebar, canvas, notTyping, writing, reviewPage, review
    /// Fixed keys of one control, which only matter while it has the keyboard.
    case local

    /// Shown under the action's name; nil when it works everywhere in ymux.
    public var title: String? {
        switch self {
        case .everywhere, .local: nil
        case .anyApp: "From any app"
        case .outsideInbox: "Outside Inbox"
        case .inbox: "In Inbox"
        case .managerPage: "On the Goal manager page, when another conversation is open"
        case .otherWindows: "On other pages and in other windows"
        case .newGoalPage: "On the New goal page"
        case .sidebar: "While the sidebar has the keyboard"
        case .canvas: "While a canvas is shown"
        case .notTyping: "Not while typing"
        case .writing: "While writing"
        case .reviewPage: "On a review"
        case .review: "On a review, not while typing"
        }
    }

    public func overlaps(_ other: ShortcutScope) -> Bool {
        if self == .local || other == .local { return false }
        return !Self.exclusive.contains([self, other])
    }
    private static let exclusive: Set<Set<ShortcutScope>> = [[.inbox, .outsideInbox], [.managerPage, .otherWindows], [.writing, .review], [.writing, .notTyping]]
}

public enum ShortcutGroup: String, Sendable, CaseIterable {
    case go = "Go", inbox = "Inbox", goal = "Goal", manager = "Goal manager", agent = "Agent", view = "View", window = "Window", writing = "Writing", review = "Review"
    // Read-only.
    case system = "macOS and editing", newGoal = "New goal page", lists = "Lists, questions and dialogs", terminal = "Discussion, canvas and terminal"
}

/// Every shortcut the user can change (#519). The raw value is what settings save, and for a menu bar
/// command it's also the command's name (`MenuCommand`), so don't rename one.
public enum ShortcutAction: String, CaseIterable, Sendable {
    // Go
    case focusSidebar, focusDiscussion, focusCanvas, focusArtifacts, focusAgent, focusReply
    case nextSidebarItem, previousSidebarItem, nextNeedsYou, previousNeedsYou, back, forward, backArrow, forwardArrow, goTo
    // Inbox
    case inboxToggle, inboxNextGoal, inboxPreviousGoal, inboxSnooze, inboxNewGoal, openCreatedGoal
    // Goal
    case newGoal, newGoalOptions, toggleGoalDone, completeReplyTarget, chooseReplyTarget, askAside, requestUpdate, showLead, openGoalInObsidian
    case rename, toggleReviewHidden, resume, projects, moveUnder, changeIcon, moveUp, moveDown, newGoalInProject
    // Goal manager
    case showManager, openGoalManager, newManagerConversation, closeManagerConversation, newManager, newWorker, reconnectCodex
    // Agent
    case interrupt, previousTab, nextTab, details, inbox, changeModel, togglePin, openNotes, reveal, refresh, hibernate, resumeAgent, detach, toggleArchive, postToDiscussion, handToLead
    // View
    case toggleSidebar, toggleInspector, showDiscussion, showCanvas, showArtifacts, showReview, zoomIn, zoomInEquals, zoomOut, zoomFit, groupByStatus, groupByProject
    // Window
    case newWindow, showWorkspace, minimizeWindow, closeWindow, shortcuts
    // Writing
    case send
    // Review
    case reviewNext, reviewPrevious, reviewViewed, reviewNextBlock, reviewPreviousBlock, reviewOpen, reviewExpand, reviewComment, reviewSideBySide, reviewKeys, reviewCommentMode

    private struct Info { let group: ShortcutGroup, title: String, keys: String?, scope: ShortcutScope, keywords: String }
    private static let info: [ShortcutAction: Info] = {
        var all: [ShortcutAction: Info] = [:]
        func add(_ group: ShortcutGroup, _ rows: [(ShortcutAction, String, String?, ShortcutScope, String)]) {
            for (action, title, keys, scope, words) in rows { all[action] = Info(group: group, title: title, keys: keys, scope: scope, keywords: words) }
        }
        add(.go, [
            (.focusSidebar, "Sidebar", "cmd+1", .everywhere, "focus, bring the window forward"),
            (.focusDiscussion, "Discussion", "cmd+2", .everywhere, "focus"),
            (.focusCanvas, "Canvas", "cmd+3", .everywhere, "focus, overview"),
            (.focusArtifacts, "Artifacts", "cmd+4", .everywhere, "focus"),
            (.focusAgent, "Agent terminal", "cmd+5", .everywhere, "focus"),
            (.focusReply, "Reply box", "cmd+r", .everywhere, "answer the next request, composer, focus"),
            (.nextSidebarItem, "Next sidebar item", "cmd+j", .outsideInbox, "down"),
            (.previousSidebarItem, "Previous sidebar item", "cmd+k", .outsideInbox, "up"),
            (.nextNeedsYou, "Next thing that needs you", "shift+cmd+j", .everywhere, "request, attention, next goal in inbox"),
            (.previousNeedsYou, "Previous thing that needs you", "shift+cmd+k", .everywhere, "request, attention, previous goal in inbox"),
            (.back, "Back", "cmd+[", .everywhere, "history"),
            (.forward, "Forward", "cmd+]", .everywhere, "history"),
            (.backArrow, "Back (second shortcut)", "cmd+left", .notTyping, "history, arrow"),
            (.forwardArrow, "Forward (second shortcut)", "cmd+right", .notTyping, "history, arrow"),
            (.goTo, "Go to a goal, project, agent or page", "cmd+p", .everywhere, "quick switcher, search, open"),
        ])
        add(.inbox, [
            (.inboxToggle, "Open or leave Inbox", "shift+cmd+i", .everywhere, "one goal at a time, focus mode"),
            (.inboxNextGoal, "Next goal", "cmd+n", .inbox, "back to the paused item"),
            (.inboxPreviousGoal, "Previous goal", "cmd+b", .inbox, "back"),
            (.inboxSnooze, "Snooze Inbox item", "shift+cmd+s", .inbox, "later"),
            (.inboxNewGoal, "New goal beside the item", "opt+cmd+n", .inbox, "create, side goal"),
            (.openCreatedGoal, "Open the goal you just made", "opt+cmd+o", .inbox, "created, new"),
        ])
        add(.goal, [
            (.newGoal, "New goal", "cmd+n", .outsideInbox, "create"),
            (.newGoalOptions, "Between the text and its options", "ctrl+tab", .newGoalPage, "chips, project, model, next action"),
            (.toggleGoalDone, "Mark goal or review as done, or reopen", "shift+cmd+d", .everywhere, "finish, complete"),
            (.completeReplyTarget, "Mark request done", "cmd+d", .everywhere, "approve, complete"),
            (.chooseReplyTarget, "Reply to a request…", nil, .everywhere, "answer"),
            (.askAside, "Ask aside", "opt+cmd+k", .everywhere, "side chat, question"),
            (.requestUpdate, "Ask for an update", nil, .everywhere, "status"),
            (.showLead, "Show lead agent", nil, .everywhere, ""),
            (.openGoalInObsidian, "Open in Obsidian", nil, .everywhere, "notes"),
            (.rename, "Rename goal or review…", nil, .everywhere, "title"),
            (.toggleReviewHidden, "Hide or show review in sidebar", nil, .reviewPage, ""),
            (.resume, "Resume snoozed goal", nil, .everywhere, "unsnooze"),
            (.projects, "Goal's projects…", nil, .everywhere, ""),
            (.moveUnder, "Move under another goal…", nil, .everywhere, "parent, subgoal"),
            (.changeIcon, "Change icon…", nil, .everywhere, ""),
            (.moveUp, "Move goal up", "opt+cmd+up", .sidebar, "reorder"),
            (.moveDown, "Move goal down", "opt+cmd+down", .sidebar, "reorder"),
            (.newGoalInProject, "New goal in this project", nil, .everywhere, "create"),
        ])
        add(.manager, [
            (.showManager, "Show Goal manager in the panel", "shift+cmd+m", .everywhere, "beside the page"),
            (.openGoalManager, "Open Goal manager", "opt+cmd+g", .everywhere, "page"),
            (.newManagerConversation, "New conversation", "cmd+t", .everywhere, "goal manager, quick chat, tab, create"),
            (.closeManagerConversation, "Close conversation", "cmd+w", .managerPage, "goal manager, tab"),
            (.newManager, "New manager…", nil, .everywhere, "create"),
            (.newWorker, "New worker…", nil, .everywhere, "create"),
            (.reconnectCodex, "Reconnect Codex", nil, .everywhere, "start"),
        ])
        add(.agent, [
            (.interrupt, "Interrupt", "cmd+.", .everywhere, "stop, cancel turn"),
            (.previousTab, "Previous agent tab", "shift+cmd+[", .everywhere, ""),
            (.nextTab, "Next agent tab", "shift+cmd+]", .everywhere, ""),
            (.details, "Agent details…", nil, .everywhere, "info"),
            (.inbox, "Agent's inbox…", nil, .everywhere, "messages"),
            (.changeModel, "Change model…", nil, .everywhere, "effort"),
            (.togglePin, "Pin to goal, or unpin", nil, .everywhere, ""),
            (.openNotes, "Open project notes", nil, .everywhere, ""),
            (.reveal, "Reveal workspace in Finder", nil, .everywhere, "folder"),
            (.refresh, "Refresh status", nil, .everywhere, ""),
            (.hibernate, "Hibernate now", nil, .everywhere, "sleep, memory"),
            (.resumeAgent, "Resume agent", nil, .everywhere, "wake"),
            (.detach, "Detach terminal", nil, .everywhere, ""),
            (.toggleArchive, "Archive agent, or unarchive", nil, .everywhere, ""),
            (.postToDiscussion, "Post to discussion", nil, .everywhere, "side chat"),
            (.handToLead, "Hand to lead", nil, .everywhere, "side chat"),
        ])
        add(.view, [
            (.toggleSidebar, "Show or hide the sidebar", "ctrl+cmd+s", .everywhere, "collapse the Inbox card"),
            (.toggleInspector, "Show or hide the agent panel", "opt+cmd+i", .everywhere, "inspector"),
            (.showDiscussion, "Discussion (second shortcut)", "opt+cmd+1", .everywhere, "tab"),
            (.showCanvas, "Canvas (second shortcut)", "opt+cmd+2", .everywhere, "tab"),
            (.showArtifacts, "Artifacts (second shortcut)", "opt+cmd+3", .everywhere, "tab"),
            (.showReview, "The goal's first review", "opt+cmd+4", .everywhere, "tab"),
            (.zoomIn, "Zoom in", "cmd++", .canvas, "bigger"),
            (.zoomInEquals, "Zoom in (second shortcut)", "cmd+=", .canvas, "bigger"),
            (.zoomOut, "Zoom out", "cmd+-", .canvas, "smaller"),
            (.zoomFit, "Fit canvas to window", "cmd+0", .canvas, "zoom"),
            (.groupByStatus, "Group goals by status", nil, .everywhere, "sidebar"),
            (.groupByProject, "Group goals by project", nil, .everywhere, "sidebar"),
        ])
        add(.window, [
            (.newWindow, "New window", "shift+cmd+n", .everywhere, ""),
            (.showWorkspace, "Show workspace", nil, .everywhere, "window"),
            (.minimizeWindow, "Minimize", "cmd+m", .everywhere, "window"),
            (.closeWindow, "Close window", "cmd+w", .otherWindows, ""),
            (.shortcuts, "Keyboard Shortcuts settings", "cmd+/", .everywhere, "help"),
        ])
        add(.writing, [(.send, "Send, create or save", "cmd+return", .writing, "reply, message, comment, goal, submit")])
        add(.review, [
            (.reviewNext, "Next page", "]", .review, "summary, step, unassigned"),
            (.reviewPrevious, "Previous page", "[", .review, "summary, step, unassigned"),
            (.reviewViewed, "Mark the step viewed and go to the next", "v", .review, ""),
            (.reviewNextBlock, "Next block of changes", "j", .review, "thread, comment, hunk, down"),
            (.reviewPreviousBlock, "Previous block of changes", "k", .review, "thread, comment, hunk, up"),
            (.reviewOpen, "Open the block in your editor", "o", .review, "highlighted, file"),
            (.reviewExpand, "Show or collapse a collapsed change", "e", .review, "expand"),
            (.reviewComment, "Comment on the selected lines", "c", .review, ""),
            (.reviewSideBySide, "Side by side or unified diffs", "s", .review, "split"),
            (.reviewKeys, "Show or hide the review keys", "?", .review, "help"),
            (.reviewCommentMode, "Switch where a new comment goes", "shift+cmd+p", .reviewPage, "send to agent, keep to post"),
        ])
        return all
    }()

    public var group: ShortcutGroup { Self.info[self]!.group }
    public var title: String { Self.info[self]!.title }
    public var scope: ShortcutScope { Self.info[self]!.scope }
    var keywords: String { Self.info[self]!.keywords }
    /// The shortcut it has until the user changes it; nil for an action that comes without one.
    public var defaultCombo: KeyCombo? { Self.defaults[self] }
    private static let defaults: [ShortcutAction: KeyCombo] = info.compactMapValues { $0.keys.flatMap { KeyCombo($0) } }

    /// Why this action can't have `combo`, or nil when it can.
    public func problem(with combo: KeyCombo) -> String? {
        if combo.key == "escape" { return "Esc always cancels or goes back. Choose another key." }
        if Self.system.contains(combo.canonical) { return "\(combo.display) is used by macOS. Choose another shortcut." }
        if !combo.command, !combo.control, !combo.isFunctionKey {
            if scope == .review {
                if combo.option { return "⌥ with a key types a character. Use the key alone, or add ⌘." }
                return combo.isNamed ? "\(combo.display) moves or scrolls in the page. Choose another key." : nil
            }
            return "Add ⌘, so the shortcut doesn't take a key you type."
        }
        if combo.control, !combo.command, !combo.option, ["left", "right", "up", "down", "space"].contains(combo.key) {
            return "\(combo.display) is used by macOS. Choose another shortcut."
        }
        if combo.control, !combo.command, !combo.isNamed || ["return", "delete", "space"].contains(combo.key) {
            return "\(combo.display) goes to terminals and text editing. Add ⌘."
        }
        return nil
    }
    /// macOS takes these before ymux sees them.
    private static let system: Set<KeyCombo> = Set(["cmd+tab", "shift+cmd+tab", "cmd+space", "opt+cmd+space", "ctrl+cmd+space", "ctrl+cmd+q", "shift+cmd+q", "shift+cmd+3", "shift+cmd+4", "shift+cmd+5"].compactMap { KeyCombo($0) })
}

/// A shortcut that can't be changed: macOS's own and the keys inside lists and dialogs. It's listed, can be
/// searched for, and blocks its keys for actions that work at the same time.
public struct FixedShortcut: Identifiable, Sendable {
    public let title: String, group: ShortcutGroup, scope: ShortcutScope, combos: [KeyCombo], keywords: String
    public var id: String { group.rawValue + "/" + title }

    private init(_ group: ShortcutGroup, _ title: String, _ keys: String, _ scope: ShortcutScope = .local, _ keywords: String = "") {
        self.group = group; self.title = title; self.scope = scope; self.keywords = keywords
        combos = keys.split(separator: " ").compactMap { KeyCombo(String($0)) }
    }
    public static let all: [FixedShortcut] = [
        .init(.system, "Undo", "cmd+z", .everywhere), .init(.system, "Redo", "shift+cmd+z", .everywhere),
        .init(.system, "Cut", "cmd+x", .everywhere), .init(.system, "Copy", "cmd+c", .everywhere, "terminal"), .init(.system, "Paste", "cmd+v", .everywhere, "terminal, dictation"),
        .init(.system, "Paste as text", "opt+shift+cmd+v", .everywhere, "plain, long paste"), .init(.system, "Select all", "cmd+a", .everywhere),
        .init(.system, "Find", "cmd+f", .everywhere, "search, discussion, review, terminal"), .init(.system, "Find next", "cmd+g", .everywhere, "match"), .init(.system, "Find previous", "shift+cmd+g", .everywhere, "match"),
        .init(.system, "Save a file edit in a review", "cmd+s", .everywhere),
        .init(.system, "Settings", "cmd+,", .everywhere, "preferences"), .init(.system, "Search the menus", "shift+cmd+/", .everywhere, "help"),
        .init(.system, "Switch between ymux windows", "cmd+`", .everywhere, "cycle"), .init(.system, "Quit ymux", "cmd+q", .everywhere),
        .init(.newGoal, "Next or previous option", "tab shift+tab left right", .local, "chip"),
        .init(.newGoal, "Open the option's picker or menu", "return space down", .local, "chip"),
        .init(.newGoal, "Back to the text", "escape"),
        .init(.lists, "Move in a list, picker or an agent's question", "up down", .local, "arrow, choose"),
        .init(.lists, "Choose, or submit an answer", "return", .local, "enter, open, default button"),
        .init(.lists, "Choose an answer or option by number", "1 2 3 4 5 6 7 8 9", .local, "digit, inbox"),
        .init(.lists, "Cancel, or close a sheet or search", "escape", .local, "dialog"),
        .init(.lists, "Leave the reply box, or Inbox when not typing", "escape", .local, "the draft stays"),
        .init(.lists, "Leave a text box", "shift+tab", .local, "previous"),
        .init(.terminal, "Next or previous gap or agent message", "left right", .local, "arrow, discussion"),
        .init(.terminal, "Expand the highlighted gap", "return", .local, "discussion"),
        .init(.terminal, "Hold to pan the canvas", "space", .local, "drag"),
    ]
}

/// The user's changes to the shortcuts, by `ShortcutAction` raw value; an empty text is no shortcut. Settings
/// saved before #519 have none, which is every default, and an action a different version of ymux knows is kept.
public struct ShortcutOverrides: Codable, Equatable, Sendable {
    private var keys: [String: String] = [:]
    public init() {}
    public init(from decoder: Decoder) throws { keys = try decoder.singleValueContainer().decode([String: String].self) }
    public func encode(to encoder: Encoder) throws { var box = encoder.singleValueContainer(); try box.encode(keys) }

    public var isEmpty: Bool { keys.isEmpty }
    public func isCustomized(_ action: ShortcutAction) -> Bool { keys[action.rawValue] != nil && combo(action) != action.defaultCombo }
    public var customized: [ShortcutAction] { ShortcutAction.allCases.filter(isCustomized) }

    /// The action's shortcut now, or nil when it has none. Text this version can't read counts as unchanged.
    public func combo(_ action: ShortcutAction) -> KeyCombo? {
        guard let text = keys[action.rawValue] else { return action.defaultCombo }
        return text.isEmpty ? nil : KeyCombo(text) ?? action.defaultCombo
    }
    public mutating func set(_ action: ShortcutAction, _ combo: KeyCombo?) {
        keys[action.rawValue] = combo == action.defaultCombo ? nil : combo?.text ?? ""
    }
    public mutating func reset(_ action: ShortcutAction) { keys[action.rawValue] = nil }
}

/// What a shortcut belongs to: an action in ymux, or the hotkey that works from any app.
public enum ShortcutTarget: Hashable, Sendable {
    case action(ShortcutAction), globalHotkey
    public var title: String {
        switch self {
        case .action(let action): action.title
        case .globalHotkey: "Global hotkey"
        }
    }
    public var scope: ShortcutScope {
        switch self {
        case .action(let action): action.scope
        case .globalHotkey: .anyApp
        }
    }
}

public enum ShortcutConflict: Hashable, Sendable {
    /// Taking its shortcut leaves this one without.
    case target(ShortcutTarget)
    /// Can't be taken: its name.
    case fixed(String)
}

public extension Settings {
    var shortcuts: ShortcutOverrides {
        get { keyboardShortcuts ?? ShortcutOverrides() }
        set { keyboardShortcuts = newValue.isEmpty ? nil : newValue }
    }

    /// The keys a target has now; the hotkey has none while it's off.
    func combo(_ target: ShortcutTarget) -> KeyCombo? {
        switch target {
        case .action(let action): shortcuts.combo(action)
        case .globalHotkey: hotkey.enabled ? hotkey.combo : nil
        }
    }

    /// Everything else that has these keys at a time when `target` would.
    func shortcutConflicts(_ combo: KeyCombo, for target: ShortcutTarget) -> [ShortcutConflict] {
        let wanted = combo.canonical, saved = shortcuts
        let others = ShortcutAction.allCases.filter { saved.combo($0)?.canonical == wanted && .action($0) != target && $0.scope.overlaps(target.scope) }
        let fixed = FixedShortcut.all.filter { $0.combos.contains { $0.canonical == wanted } && $0.scope.overlaps(target.scope) }
        let global = target != .globalHotkey && self.combo(.globalHotkey)?.canonical == wanted
        return fixed.map { .fixed($0.title) } + (global ? [.target(.globalHotkey)] : []) + others.map { .target(.action($0)) }
    }

    /// Targets that share their keys now, and with what. The page never leaves any, but a new version's default can
    /// meet a shortcut the user chose before.
    func shortcutClashes() -> [ShortcutTarget: [ShortcutConflict]] {
        guard !shortcuts.isEmpty || hotkey.enabled else { return [:] }
        var clashes: [ShortcutTarget: [ShortcutConflict]] = [:]
        for target in [.globalHotkey] + ShortcutAction.allCases.map(ShortcutTarget.action) {
            guard let combo = combo(target) else { continue }
            let found = shortcutConflicts(combo, for: target)
            if !found.isEmpty { clashes[target] = found }
        }
        return clashes
    }

    /// Gives `target` the keys, and takes them from whatever had them; nil leaves it without.
    mutating func setShortcut(_ combo: KeyCombo?, for action: ShortcutAction) {
        if let combo { takeShortcut(combo, for: .action(action)) }
        shortcuts.set(action, combo)
    }
    mutating func setHotkey(_ key: GlobalHotkey) {
        if key.enabled { takeShortcut(key.combo, for: .globalHotkey) }
        globalHotkey = key
    }
    private mutating func takeShortcut(_ combo: KeyCombo, for target: ShortcutTarget) {
        for case .target(let other) in shortcutConflicts(combo, for: target) {
            switch other {
            case .action(let action): shortcuts.set(action, nil)
            case .globalHotkey: var key = hotkey; key.enabled = false; globalHotkey = key
            }
        }
    }
    /// Every shortcut back to its default. The hotkey's keys too, but not whether it's on.
    mutating func resetShortcuts() {
        keyboardShortcuts = nil
        guard var key = globalHotkey else { return }
        let enabled = key.enabled
        key = .default; key.enabled = enabled
        globalHotkey = key == .default ? nil : key
    }
}

public extension GlobalHotkey {
    /// Its keys as every other shortcut has them, to compare and show.
    var combo: KeyCombo {
        KeyCombo(KeyCombo.name(forKeyCode: keyCode) ?? key, command: command, option: option, control: control, shift: shift)
    }
}

// MARK: Searching

/// What the Keyboard Shortcuts page searches for: words, or keys pressed in its capture mode.
public enum ShortcutQuery: Equatable, Sendable {
    case text(String), keys(KeyCombo)
    public var isEmpty: Bool { if case .text(let text) = self { return text.trimmingCharacters(in: .whitespaces).isEmpty }; return false }
}

/// A line of the page: an action's shortcut, the hotkey or a fixed one.
public struct ShortcutRow: Identifiable, Sendable {
    public enum Kind: Sendable { case target(ShortcutTarget), fixed(FixedShortcut) }
    public let kind: Kind
    public let combos: [KeyCombo]
    /// Nil for a fixed one.
    public var target: ShortcutTarget? { if case .target(let target) = kind { target } else { nil } }
    public var id: String {
        switch kind {
        case .target(.action(let action)): action.rawValue
        case .target(.globalHotkey): "globalHotkey"
        case .fixed(let fixed): fixed.id
        }
    }
    public var title: String {
        switch kind {
        case .target(let target): target.title
        case .fixed(let fixed): fixed.title
        }
    }
    public var scope: ShortcutScope {
        switch kind {
        case .target(let target): target.scope
        case .fixed(let fixed): fixed.scope
        }
    }
    /// Nil for the hotkey, which has its own place on the page.
    public var group: ShortcutGroup? {
        switch kind {
        case .target(.action(let action)): action.group
        case .target(.globalHotkey): nil
        case .fixed(let fixed): fixed.group
        }
    }
    private var words: String {
        let extra = switch kind {
        case .target(.action(let action)): action.keywords
        case .target(.globalHotkey): "bring ymux to the front, any app, system-wide, show, hide"
        case .fixed(let fixed): fixed.keywords
        }
        return [title, group?.rawValue ?? "", scope.title ?? "", extra].joined(separator: " ").lowercased()
    }

    public static func all(_ settings: Settings) -> [ShortcutRow] {
        let shortcuts = settings.shortcuts
        // The hotkey is found by its keys also while it's off, when they're what turning it on would use.
        return [ShortcutRow(kind: .target(.globalHotkey), combos: [settings.hotkey.combo])]
            + ShortcutAction.allCases.map { ShortcutRow(kind: .target(.action($0)), combos: shortcuts.combo($0).map { [$0] } ?? []) }
            + FixedShortcut.all.map { ShortcutRow(kind: .fixed($0), combos: $0.combos) }
    }

    /// Text finds an action by its name, group, scope or related words (every word must be there), or by its
    /// keys: "⌘K" and "cmd+k" find exactly that shortcut, or failing that ones that add modifiers to it, and "⇧⌘"
    /// every shortcut with those modifiers. Captured keys find exactly that shortcut.
    public static func matching(_ query: ShortcutQuery, in rows: [ShortcutRow]) -> [ShortcutRow] {
        switch query {
        case .keys(let combo):
            return rows.filter { $0.combos.contains { $0.canonical == combo.canonical } }
        case .text(let text):
            guard !query.isEmpty else { return rows }
            let words = text.lowercased().split(separator: " ").map(String.init)
            var found = Set(rows.filter { row in let all = row.words; return words.allSatisfy(all.contains) }.map(\.id))
            if let parsed = KeyCombo.parse(text) {
                func has(_ combo: KeyCombo) -> Bool {
                    (combo.command || !parsed.command) && (combo.option || !parsed.option) && (combo.control || !parsed.control) && (combo.shift || !parsed.shift)
                        && (parsed.key == nil || combo.key == parsed.key)
                }
                // One letter is any shortcut on that key.
                let modified = parsed.command || parsed.option || parsed.control || parsed.shift
                let exact = (modified ? KeyCombo(text) : nil).map { wanted in rows.filter { $0.combos.contains { $0.canonical == wanted.canonical } } } ?? []
                found.formUnion((exact.isEmpty ? rows.filter { $0.combos.contains(where: has) } : exact).map(\.id))
            }
            return rows.filter { found.contains($0.id) }
        }
    }
}
