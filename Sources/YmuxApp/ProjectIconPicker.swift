import SwiftUI
import YmuxCore

struct ProjectIconView: View {
    let icon: ProjectIcon
    var body: some View {
        Image(systemName: icon.symbol).frame(width: 22)
            .accessibilityLabel(icon.title + " project icon")
    }
}

struct ProjectIconPicker: View {
    @ObservedHost var model: any WorkspaceHost
    let projectID: String
    @Environment(\.dismiss) private var dismiss
    @State private var selection = ""
    @State private var query = ""
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme
    private var matches: [ProjectIcon] { ProjectIcon.matching(query) }
    private var suggested: ProjectIcon {
        let project = model.view.projects.first { $0.id == projectID }
        return ProjectIcon.named(project?.suggestedIconID) ?? ProjectIcon.suggest(name: model.view.goalProjectName(projectID))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Project icon").font(.title2.bold())
            Text(model.view.goalProjectName(projectID)).font(.headline).lineLimit(2)
            Label("Selected: " + (ProjectIcon.named(selection) ?? suggested).title, systemImage: (ProjectIcon.named(selection) ?? suggested).symbol).foregroundStyle(.secondary)
            Text("Used for this project and goals where it is the primary project.").font(.callout).foregroundStyle(.secondary)
            Button { selection = "" } label: {
                HStack {
                    Image(systemName: suggested.symbol)
                    Text("Automatic · " + suggested.title)
                    Spacer()
                    if selection.isEmpty { Image(systemName: "checkmark") }
                }.padding(10).frame(maxWidth: .infinity)
                    .background(selection.isEmpty ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain).accessibilityLabel("Automatic icon").accessibilityValue(selection.isEmpty ? "Selected" : "")
            HStack {
                TextField("Search icons", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search icons")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("Clear search").accessibilityLabel("Clear icon search")
                }
            }
            Text("\(matches.count) of \(ProjectIcon.choices.count) icons").font(.caption).foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id("icon-search-top")
                        if matches.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "magnifyingglass").font(.title2)
                                Text("No matching icons").font(.headline)
                                Text("Try a topic like guitar, hiking or database.").font(.callout)
                            }.foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 36)
                        } else {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                                ForEach(matches) { icon in
                                    Button { selection = icon.id } label: {
                                        VStack(spacing: 7) {
                                            Image(systemName: icon.symbol).font(.title3)
                                            Text(icon.title).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                                        }.frame(maxWidth: .infinity).frame(height: 64)
                                            .background(selection == icon.id ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selection == icon.id ? Color.accentColor : Color.clear))
                                    }.buttonStyle(.plain).accessibilityLabel(icon.title + " icon").accessibilityValue(selection == icon.id ? "Selected" : "")
                                }
                            }.padding(2)
                        }
                    }
                }.frame(height: 280)
                    .onChange(of: query) { _, _ in proxy.scrollTo("icon-search-top", anchor: .top) }
            }
            if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save icon") {
                    do { try model.setProjectIcon(projectID, iconID: selection.isEmpty ? nil : selection); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 520)
            .onAppear { selection = model.view.state.projectIcons?[projectID] ?? "" }
    }
}
