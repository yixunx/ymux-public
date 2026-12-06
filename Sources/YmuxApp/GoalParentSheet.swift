import SwiftUI
import YmuxCore

struct GoalParentSheet: View {
    @ObservedHost var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goal: Goal
    @Environment(\.dismiss) private var dismiss
    @State private var parentID = ""
    @State private var revision = 0
    private var parents: [Goal] {
        let excluded = Set([goal.id] + workspaceView.goalDescendants(goal.id).map(\.id))
        return workspaceView.orderedGoals.filter { !excluded.contains($0.id) && workspaceView.goalAncestors($0.id) != nil && (goal.status == "done" || $0.status != "done") }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Organize goal").font(.title2.bold())
            Text(goal.title).font(.callout)
            Picker("Parent goal", selection: $parentID) {
                Text("Top level").tag("")
                ForEach(parents) { parent in
                    Text(parent.title + " · " + (workspaceView.state.sessions.first { $0.id == parent.managerID }?.title ?? "Manager")).tag(parent.id)
                }
                if !parentID.isEmpty && !parents.contains(where: { $0.id == parentID }) { Text("Unavailable parent — choose another").tag(parentID) }
            }
            Text("Subgoals keep their own manager and conversation. Their human actions appear on ancestors; a snoozed ancestor pauses new work. All subgoals must finish before their parent can be completed.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Spacer()
                Button("Save relationship") {
                    do { try model.setGoalParent(goal.id, parentID: parentID.isEmpty ? nil : parentID, expectedRevision: revision); dismiss() }
                    catch { model.ui.errorMessage = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 490)
            .onAppear { parentID = goal.parentGoalID ?? ""; revision = goal.revision }
    }
}
