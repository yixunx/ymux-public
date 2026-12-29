import SwiftUI
import AppKit
import YmuxCore

/// One workspace window (#166). The app's client selection (`model.ui`) belongs
/// to the active window, the one most recently made key; every other window keeps
/// its own selection here and shows that. Switching windows swaps them, so the
/// client's goal/agent logic (menus, reconciliation) needs no window.
@MainActor final class WorkspaceWindow: ObservableObject, Identifiable {
    let id = UUID()
    let commands = WorkspaceCommands()
    /// Per-window native feed store so switching away to Codex/Claude and back preserves
    /// `agy` feed presentation caches, drafts, expansion sets, and scroll anchors.
    let feedStore = AgentFeedSessionStore()
    weak var window: NSWindow?
    var paneLayout: PaneLayoutKeeper?
    /// The first window opened that's still open. Only it switches Obsidian
    /// workspaces and saves layout preferences.
    @Published var isPrimary: Bool
    private(set) var isActive = false
    private var selection = WorkspaceUIState.WindowSelection()
    init(primary: Bool) { isPrimary = primary }

    func selectedID(_ model: any WorkspaceHost) -> String? { isActive ? model.ui.selectedID : selection.sessionID }
    func selectedGoalID(_ model: any WorkspaceHost) -> String? { isActive ? model.ui.selectedGoalID : selection.goalID }
    func selected(_ model: any WorkspaceHost) -> Session? { selectedID(model).flatMap { id in model.view.session(id) } }

    func selection(on model: any WorkspaceHost) -> WorkspaceUIState.WindowSelection {
        isActive || model is RemoteHost ? model.ui.windowSelection : selection
    }

    func restoreSelection(_ value: WorkspaceUIState.WindowSelection, on model: any WorkspaceHost) {
        if isActive || model is RemoteHost { model.ui.restore(value) }
        else { selection = value }
    }

    /// A destination owned by this window updates its selection without sending a window-wide navigation request.
    func selectGoal(_ id: String, on model: any WorkspaceHost) {
        if isActive || model is RemoteHost {
            if model.ui.selectedGoalID != id { model.ui.selectGoal(id) }
        } else if selection.goalID != id, let goal = model.view.goal(id) {
            selection = .init(sessionID: model.view.pinnedSessionID(for: id) ?? goal.managerID,
                              goalID: id, projectPath: model.view.goalProjectIDs(goal).first)
        }
    }

    func selectSession(_ id: String, on model: any WorkspaceHost) {
        if isActive || model is RemoteHost { model.ui.selectedID = id }
        else { selection.sessionID = id }
    }

    /// Keeps the client selection as this window's own.
    func deactivate(_ model: any WorkspaceHost) {
        guard isActive else { return }
        selection = model.ui.windowSelection; isActive = false
    }
    /// Gives the client this window's selection (a new window has none), or,
    /// with `adopting`, takes the client's as this window's.
    func activate(_ model: any WorkspaceHost, adopting: Bool = false) {
        guard !isActive else { return }
        isActive = true
        if !adopting { model.ui.restore(selection) }
    }
}

private struct WorkspaceWindowKey: EnvironmentKey { static let defaultValue: WorkspaceWindow? = nil }
extension EnvironmentValues {
    /// The window a view is in. Nil outside a workspace window, where the
    /// app's client selection applies.
    var workspaceWindow: WorkspaceWindow? {
        get { self[WorkspaceWindowKey.self] }
        set { self[WorkspaceWindowKey.self] = newValue }
    }
}
@MainActor extension Optional where Wrapped == WorkspaceWindow {
    func selectedID(_ model: any WorkspaceHost) -> String? { if let self { return self.selectedID(model) }; return model.ui.selectedID }
    func selectedGoalID(_ model: any WorkspaceHost) -> String? { if let self { return self.selectedGoalID(model) }; return model.ui.selectedGoalID }
    func selected(_ model: any WorkspaceHost) -> Session? { if let self { return self.selected(model) }; return model.ui.selected }
    /// Whether model-wide requests (open a goal, a conversation) are for this window.
    var receivesRequests: Bool { self?.isActive ?? true }
}
