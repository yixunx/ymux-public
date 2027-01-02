import SwiftUI
import YmuxProtocol

/// Pinned entries stay visible even when finished, as on the Mac.
struct ArtifactSections {
    typealias Item = HostAPI.Artifact
    var pinned: [Item] = [], apps: [Item] = [], links: [Item] = [], files: [Item] = [], finished: [Item] = []

    init(_ items: [Item]) {
        for item in items.reversed() {
            if item.pinnedAt != nil { pinned.append(item) }
            else if item.finishedAt != nil { finished.append(item) }
            else if item.appSnapshot != nil { apps.append(item) }
            else if item.macPath != nil { files.append(item) }
            else { links.append(item) }
        }
        pinned.sort {
            if ($0.appSnapshot != nil) != ($1.appSnapshot != nil) { return $0.appSnapshot != nil }
            return $0.pinnedAt! > $1.pinnedAt!
        }
        finished.sort { $0.finishedAt! > $1.finishedAt! }
    }
}

extension HostAPI.Artifact {
    var macPath: String? {
        if let worktree { return worktree }
        guard let file = URL(string: url), file.isFileURL else { return nil }
        return file.path
    }

    /// Only permit web links and the same Obsidian open links accepted by the host.
    var externalLink: URL? {
        guard let parts = URLComponents(string: url), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        switch parts.scheme?.lowercased() {
        case "https", "http": return parts.url
        case "obsidian":
            guard host == "open", parts.path.isEmpty, parts.port == nil,
                  let items = parts.queryItems, items.count == 2, Set(items.map(\.name)) == ["vault", "file"],
                  items.allSatisfy({ $0.value?.isEmpty == false }) else { return nil }
            return parts.url
        default: return nil
        }
    }
    var readableLink: String {
        guard let link = externalLink else { return url }
        if link.scheme == "obsidian", let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems {
            return ["vault", "file"].compactMap { name in items.first { $0.name == name }?.value }.joined(separator: "/")
        }
        return link.formatted(.url)
    }
}

struct ArtifactsView: View {
    let model: AppModel
    let goalID: String
    let returnToGoal: () -> Void
    @State private var expanded = false

    var body: some View {
        let items = model.details[goalID]?.artifacts
        let groups = ArtifactSections(items ?? [])
        List {
            section("Pinned", groups.pinned)
            section("Apps", groups.apps)
            section("Links & Notes", groups.links)
            section("Files & Worktrees", groups.files)
            if !groups.finished.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $expanded) {
                        rows(groups.finished)
                    } label: {
                        Text("Finished · \(groups.finished.count)").font(.headline)
                    }.accessibilityIdentifier("finishedArtifacts")
                }
            }
        }
        .overlay {
            if items == nil && model.connection == .connected { ProgressView() }
            else if items?.isEmpty != false {
                ContentUnavailableView(items == nil ? "Artifacts unavailable" : "No artifacts yet", systemImage: "paperclip",
                                       description: Text(items == nil ? "Connect to your Mac to load this goal." : "Apps, links and files saved to this goal will appear here."))
            }
        }
        .navigationTitle("Artifacts").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .task(id: model.connection == .connected) { await model.open(goalID) }
        .refreshable { await model.refresh() }
    }

    @ViewBuilder private func section(_ title: String, _ items: [HostAPI.Artifact]) -> some View {
        if !items.isEmpty { Section(title) { rows(items) } }
    }

    private func rows(_ items: [HostAPI.Artifact]) -> some View {
        ForEach(items, id: \.url) { item in
            if let snapshot = item.appSnapshot {
                if model.supportsInlineApps && model.supports(.artifactsApps) && InlineApp.snapshot(snapshot, belongsTo: .goal(goalID)) {
                    ArtifactAppLink(model: model, goalID: goalID, item: item, snapshot: snapshot, returnToGoal: returnToGoal)
                        .id(snapshot)
                } else {
                    ArtifactLabel(item: item, symbol: "app", subtitle: "Connect to an updated host to open this app.")
                }
            } else if let path = item.macPath {
                ArtifactLabel(item: item, symbol: item.worktree == nil ? "doc" : "arrow.triangle.branch",
                              subtitle: (item.worktree == nil ? "On Mac" : "Worktree on Mac") + " · " + path)
                    .contextMenu { Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = path } }
            } else if let url = item.externalLink {
                Link(destination: url) {
                    ArtifactLabel(item: item, symbol: url.scheme == "obsidian" ? "note.text" : "link", subtitle: item.readableLink)
                }.contextMenu { Button("Copy Link", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.url } }
            } else {
                ArtifactLabel(item: item, symbol: "link", subtitle: "Link unavailable")
            }
        }
    }
}

private struct ArtifactLabel: View {
    let item: HostAPI.Artifact
    let symbol: String
    let subtitle: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 22).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline).foregroundStyle(.primary)
                if let detail = item.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                if item.pinnedAt != nil && item.finishedAt != nil { Text("Finished").font(.caption).foregroundStyle(.secondary) }
            }
        }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

private struct ArtifactAppLink: View {
    let model: AppModel
    let item: HostAPI.Artifact
    let returnToGoal: () -> Void
    @State private var app: PhoneInlineApp

    init(model: AppModel, goalID: String, item: HostAPI.Artifact, snapshot: String, returnToGoal: @escaping () -> Void) {
        self.model = model; self.item = item; self.returnToGoal = returnToGoal
        let ref = InlineApp.Ref(goalID: goalID, artifactID: item.url)
        _app = State(initialValue: PhoneInlineApp(ref: ref, snapshot: snapshot, title: item.title, model: model))
    }
    var body: some View {
        NavigationLink {
            InlineAppPane(app: app, returnToGoal: returnToGoal)
        } label: {
            ArtifactLabel(item: item, symbol: "app", subtitle: app.hasSavedState ? "Continue · Saved" : "Open app")
        }.accessibilityIdentifier("artifactApp")
        .task(id: model.connection == .connected) {
            if model.connection == .connected { await app.refreshStateHint() }
        }
    }
}
