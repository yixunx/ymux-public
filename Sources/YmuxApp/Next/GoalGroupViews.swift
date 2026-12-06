import SwiftUI
import YmuxCore

/// The sidebar groups' actions (#373). Groups are this Mac's, so every host's goal is put in
/// one by its `SidebarOrder` key on this Mac's coordinator; the goal's host isn't asked.
@MainActor enum GoalGroupActions {
    /// This Mac's coordinator, which keeps every host's groups.
    static func local(_ model: any WorkspaceHost) -> Coordinator? { (model as? Coordinator) ?? RemoteHosts.shared.localModel }
    static func key(_ model: any WorkspaceHost, _ goalID: String) -> String { SidebarOrder.key(host: (model as? RemoteHost)?.config.id, goal: goalID) }
    static func set(_ model: any WorkspaceHost, _ goalID: String, group: String?) {
        guard let local = local(model) else { return }
        do { try local.setGoalGroup(key(model, goalID), to: group) } catch { local.ui.errorMessage = error.localizedDescription }
    }
    static func delete(_ local: Coordinator, _ group: GoalGroup) { local.deleteGoalGroup(group.id) }
}

/// Move to Group ▸ in a goal's menu (#373), where Star was (#214, first because it's used most,
/// #271): the groups, the one the goal is in checked, then New Group… (which also moves the goal
/// into it) and Remove from Group. Starred became one of the groups, so there's no separate
/// Add to Starred: a second way in that names one group would stop making sense once the user
/// renames or deletes it, and Starred is listed here like the others.
struct GoalGroupMenu: View {
    let model: any WorkspaceHost
    let goalID: String
    var body: some View {
        if let local = GoalGroupActions.local(model) {
            let key = GoalGroupActions.key(model, goalID), groups = local.goalGroups
            let current = local.goalGroupID(ofKey: key)
            Menu("Move to Group") {
                ForEach(groups) { group in
                    Toggle(group.name, isOn: Binding(get: { current == group.id }, set: { on in GoalGroupActions.set(model, goalID, group: on ? group.id : nil) }))
                }
                if !groups.isEmpty { Divider() }
                Button("New Group…") { GoalGroupPrompt.shared.present(.new(moving: key)) }
                if current != nil {
                    Divider()
                    Button("Remove from Group") { GoalGroupActions.set(model, goalID, group: nil) }
                }
            }
        }
    }
}

/// New Group and Rename Group's name sheet (#373), presented from any menu.
@MainActor final class GoalGroupPrompt: ObservableObject {
    static let shared = GoalGroupPrompt()
    enum Kind: Equatable {
        /// `moving`: the goal (a `SidebarOrder` key) that goes into the new group.
        case new(moving: String?)
        case rename(String)
    }
    struct Request: Identifiable { let kind: Kind; let id = UUID() }
    @Published var request: Request?
    func present(_ kind: Kind) { request = Request(kind: kind) }
}

/// The sidebar's host for the prompt, when it shows this Mac's coordinator.
struct GoalGroupPromptModifier: ViewModifier {
    let model: Coordinator?
    func body(content: Content) -> some View {
        if let model { content.modifier(GoalGroupPromptHost(model: model)) } else { content }
    }
}

struct GoalGroupPromptHost: ViewModifier {
    let model: Coordinator
    @ObservedObject private var prompt = GoalGroupPrompt.shared
    func body(content: Content) -> some View {
        content.sheet(item: $prompt.request) { GoalGroupNameSheet(model: model, kind: $0.kind) }
    }
}

private struct GoalGroupNameSheet: View {
    let model: Coordinator
    let kind: GoalGroupPrompt.Kind
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme
    private var renaming: String? { if case .rename(let id) = kind { id } else { nil } }
    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("Group name")).accessibilityIdentifier("groupName")
            if let error { Text(error).foregroundStyle(theme.dangerColor) }
        }
        .formStyle(.grouped).frame(width: 360)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button(renaming == nil ? "Create" : "Rename") { save() }
                    .keyboardShortcut(.defaultAction).disabled(GoalGroups.validName(name) == nil)
            }
        }
        .onAppear { if let renaming { name = model.goalGroups.first { $0.id == renaming }?.name ?? "" } }
    }
    private func save() {
        do {
            switch kind {
            case .rename(let id): try model.renameGoalGroup(id, to: name)
            case .new(let moving):
                let group = try model.createGoalGroup(named: name)
                if let moving { try model.setGoalGroup(moving, to: group.id) }
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
