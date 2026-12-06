import SwiftUI
import YmuxProtocol

/// A new goal from the phone: the Mac's New goal sheet in short.
struct NewGoalView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var detail = ""
    @State private var projectID = ""
    @State private var newProject = false
    @State private var modelID = ""
    @State private var showArchived = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title).accessibilityIdentifier("goalTitle")
                    TextField("What should the lead know?", text: $detail, axis: .vertical).lineLimit(4...12)
                }
                Section {
                    let archived = model.archivedProjectIDs
                    Picker("Project", selection: $projectID) {
                        Text("Let the lead choose").tag("")
                        // Archived projects (#298) only when shown; a chosen one stays listed.
                        ForEach(model.projects.filter { !archived.contains($0.id) || showArchived || $0.id == projectID }, id: \.id) { project in
                            Text(archived.contains(project.id) ? project.name + " (archived)" : project.name).tag(project.id)
                        }
                    }
                    if projectID.isEmpty { Toggle("Start a new project", isOn: $newProject) }
                    if !archived.isEmpty {
                        Toggle("Show \(archived.count) archived project\(archived.count == 1 ? "" : "s")", isOn: $showArchived).accessibilityIdentifier("showArchivedProjects")
                    }
                } header: { Text("Project") } footer: {
                    if model.archivedProjectIDs.contains(projectID) { Text("Creating a goal here unarchives the project on your Mac.") }
                }
                Section("Lead model") {
                    Picker("Model", selection: $modelID) {
                        Text("Default").tag("")
                        ForEach(PhoneModelGroup.groups(model.models)) { group in
                            if let title = group.title {
                                Section(title) { ForEach(group.models, id: \.id) { Text($0.label).tag($0.id) } }
                            } else {
                                ForEach(group.models, id: \.id) { Text($0.label).tag($0.id) }
                            }
                        }
                    }
                }
                if model.connection != .connected {
                    Section { Text("You're offline: the goal is created when ymux on your Mac is reachable again.").foregroundStyle(.secondary) }
                }
            }
            .task { await model.reloadChoices() }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("New goal").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { await model.createGoal(title: t, detail: detail, projectID: projectID.isEmpty ? nil : projectID, model: modelID.isEmpty ? nil : modelID, newProject: projectID.isEmpty && newProject) }
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.count > 200 || detail.count > 8000)
                    .accessibilityIdentifier("createGoal")
                }
            }
        }
    }
}
