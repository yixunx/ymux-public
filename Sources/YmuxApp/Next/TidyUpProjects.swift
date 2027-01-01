import SwiftUI
import YmuxCore

/// Settings → General → Tidy Up Projects (#298): projects with no open goal and no activity for
/// 30 days, to archive together, and the archived ones, to bring back. ymux suggests; only the
/// user archives. Archiving sets the status in PROJECT.md.
struct TidyUpProjectsSheet: View {
    @ObservedObject var model: Coordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceTheme) private var theme
    @State private var selected: Set<String> = []
    /// The suggestions when the sheet opened, so a row doesn't vanish while you choose; archiving refreshes them.
    @State private var candidates: [(project: Project, activity: ProjectActivity)] = []
    static let idleDays = 30

    var body: some View {
        let view = model.view
        let archived = view.archivedCatalogProjects
        let activity = view.projectActivity()
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Tidy Up Projects").font(.headline)
                Text("Projects with no open goals and no activity in the last \(Self.idleDays) days. Archiving sets the status in PROJECT.md to archived and keeps the folder in place. The project leaves New goal, quick chat and the goal manager's project list. Giving a goal work in it brings it back.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(20)
            Divider()
            List {
                Section {
                    if candidates.isEmpty {
                        Text("No idle projects. Every project has an open goal or recent activity.").foregroundStyle(.secondary)
                    }
                    ForEach(candidates, id: \.project.id) { item in
                        Toggle(isOn: Binding(get: { selected.contains(item.project.id) }, set: { on in if on { selected.insert(item.project.id) } else { selected.remove(item.project.id) } })) {
                            row(item.project, detail: Self.detail(item.activity))
                        }.toggleStyle(.checkbox).accessibilityIdentifier("tidyUp:" + item.project.name)
                    }
                } header: {
                    HStack {
                        Text("Idle for \(Self.idleDays) days")
                        Spacer()
                        if !candidates.isEmpty {
                            Button(selected.count == candidates.count ? "Select None" : "Select All") {
                                selected = selected.count == candidates.count ? [] : Set(candidates.map(\.project.id))
                            }.buttonStyle(.link).font(.caption)
                        }
                    }
                }
                if !archived.isEmpty {
                    Section("Archived") {
                        ForEach(archived, id: \.id) { project in
                            HStack {
                                row(project, detail: activity[project.id].map(Self.detail) ?? "")
                                Spacer()
                                Button("Unarchive") { perform([project.id], archived: false) }.accessibilityIdentifier("unarchive:" + project.name)
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text("ymux never archives a project on its own.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(selected.isEmpty ? "Archive" : "Archive \(selected.count) Project\(selected.count == 1 ? "" : "s")") { perform(Array(selected), archived: true) }
                    .keyboardShortcut(.defaultAction).disabled(selected.isEmpty).accessibilityIdentifier("archiveSelectedProjects")
            }.padding(16)
        }
        .frame(width: 560, height: 520)
        .task {
            await model.discoverProjectsAsync()
            reload()
        }
    }

    private func row(_ project: Project, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: model.view.projectIcon(project.id).symbol).frame(width: 18).foregroundStyle(theme.secondaryTextColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(project.name).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }

    private func perform(_ ids: [String], archived: Bool) {
        do { try model.setProjectsArchived(ids, archived: archived) } catch { model.errorMessage = error.localizedDescription; return }
        reload()
    }
    private func reload() {
        candidates = model.view.tidyUpCandidates(idleDays: Self.idleDays)
        selected.formIntersection(Set(candidates.map(\.project.id)))
    }

    /// "Last activity 3 months ago · 4 done goals".
    static func detail(_ a: ProjectActivity) -> String {
        var parts: [String] = []
        if let last = a.lastActivity {
            let when = last.formatted(.relative(presentation: .named))
            parts.append(a.fromFolder ? "No goals in ymux · folder changed \(when)" : "Last activity \(when)")
        } else { parts.append("No activity recorded") }
        if a.doneGoals > 0 { parts.append("\(a.doneGoals) done goal\(a.doneGoals == 1 ? "" : "s")") }
        if a.openGoals > 0 { parts.append("\(a.openGoals) open goal\(a.openGoals == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}
