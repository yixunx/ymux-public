import SwiftUI
import YmuxCore

struct GoalProjectsSheet: View {
    @ObservedHost var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goal: Goal
    @Environment(\.dismiss) private var dismiss
    @State private var primary = ""
    @State private var included: Set<String> = []
    @State private var revision = 0
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Goal projects").font(.title2.bold())
            Text(goal.title).font(.callout)
            LabeledContent("Primary project") { ProjectChoiceButton(model: model, selection: $primary, noneTitle: "Let the owner choose") }
            Text("Additional projects").font(.caption)
            // Type to filter, like every project selector (#142).
            ProjectPicker(targets: workspaceView.projectTargets().filter { $0.targetID != primary }, archivedTargets: workspaceView.projectTargets(archived: true).filter { $0.targetID != primary }, current: "", choose: { id in
                if included.contains(id) { included.remove(id) } else { included.insert(id) }
            }, checked: included, focusOnAppear: false, height: 200)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.25)))
                .disabled(primary.isEmpty)
            Text(primary.isEmpty ? "The owner will choose a project when agent work resumes." : "Changing the primary project replaces the owner after its current turn settles. The goal and discussion stay here.").font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Spacer()
                Button("Save projects") {
                    do {
                        let secondary = workspaceView.projects.map(\.id).filter { $0 != primary && included.contains($0) }
                        try model.setGoalProjects(goal.id, projectIDs: primary.isEmpty ? [] : [primary] + secondary, expectedRevision: revision)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 440)
            .onAppear {
                let ids = workspaceView.goalProjectIDs(goal); primary = ids.first ?? ""; included = Set(ids); revision = goal.revision
            }
    }
}
