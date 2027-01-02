import SwiftUI
import AppKit
import YmuxCore
import YmuxProtocol
import YmuxInlineApps

/// A goal's Artifacts tab: the links and worktrees its agents recorded.
struct NextArtifactsPage: View {
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goal: Goal
    @Environment(\.agentPanelSelection) private var panel
    private var activeApp: InlineAppController? {
        guard let app = panel?.mode.app, app.ref.surface == .goal(goal.id), app.ref.artifactID != nil,
              app.page.host === (model as? InlineAppHost) else { return nil }
        return app
    }
    @State private var editing: GoalArtifact?
    @State private var deleting: GoalArtifact?
    @State private var deletingFolder = false
    @State private var error: String?
    /// ⌘F's filter text (#169); nil while the find bar is closed.
    @State private var query: String?
    @FocusState private var findFocused: Bool
    /// Worktree path → URLs of the pull requests made from it (#171), found off the main thread.
    @State private var pullRequests: [String: [String]] = [:]
    /// Obsidian note link → its file, for Copy Path and Reveal in Finder, found off the main thread.
    @State private var notePaths: [String: String] = [:]
    /// The Finished section (#316) starts collapsed; a ⌘F search shows its matches anyway.
    @State private var showsFinished = false
    @State private var editingList = false
    @State private var removals: [Removal] = []

    private struct Removal {
        let token: UUID
        let expiresAt = Date().addingTimeInterval(8)
    }

    private var editsUnavailable: String? { (model as? RemoteHost)?.artifactEditsUnavailable }
    var body: some View {
        let all = goal.artifacts ?? []
        let artifacts = all.filter { $0.matches(query ?? "") }
        let pinned = GoalArtifact.pinned(artifacts)
        let unpinned = artifacts.filter { !$0.isPinned }
        let current = unpinned.filter { !$0.isFinished }, finished = GoalArtifact.finished(unpinned)
        let searching = !(query ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        VStack(spacing: 0) {
            if query != nil { findBar(matches: artifacts.count, total: all.count) }
            if let error {
                Text(error).font(.callout).foregroundStyle(theme.dangerColor).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
            }
            if let editsUnavailable, !all.isEmpty {
                Text(editsUnavailable).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
            }
            if all.isEmpty {
                ContentUnavailableView("No artifacts yet", systemImage: "paperclip", description: Text("Apps, links, files and worktrees for this goal appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if artifacts.isEmpty {
                ContentUnavailableView.search(text: query ?? "").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Expose the row buttons to accessibility.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !pinned.isEmpty {
                            sectionHeading("Pinned", count: pinned.count)
                            ForEach(pinned) { artifact in row(artifact, all: all) }
                        }
                        ForEach(GoalArtifact.sections(current), id: \.kind) { section in
                            sectionHeading(Self.heading(section.kind), count: section.artifacts.count)
                            ForEach(section.artifacts) { artifact in row(artifact, all: all) }
                        }
                        if !finished.isEmpty {
                            let expanded = showsFinished || searching
                            Button { showsFinished.toggle() } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(expanded ? 90 : 0))
                                    Text("Finished · \(finished.count)").font(.subheadline.weight(.semibold))
                                }.foregroundStyle(.secondary).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(searching)
                            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 2)
                            .help(expanded ? "Hide finished artifacts" : "Show finished artifacts")
                            .accessibilityLabel("Finished, \(finished.count) artifacts").accessibilityValue(expanded ? "expanded" : "collapsed")
                            .accessibilityAddTraits(.isHeader)
                            if expanded { ForEach(finished) { artifact in row(artifact, all: all) } }
                        }
                    }
                    // Full width, so a lone Finished heading (every entry finished) stays on the left.
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
                }
            }
            if let removal = removals.last {
                HStack(spacing: 8) {
                    Text("Removed").foregroundStyle(.secondary)
                    Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                    Button("Undo") { undo(removal) }.disabled(editingList || editsUnavailable != nil)
                }
                .font(.callout).frame(maxWidth: .infinity)
                .padding(.vertical, 8).background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
        }
        .onChange(of: goal.artifacts) { _, artifacts in
            guard let app = activeApp else { return }
            guard let item = artifacts?.first(where: { $0.id == app.ref.artifactID }) else { panel?.dismissApp(); return }
            if item.appBlock != app.block { open(item) }
        }
        .onChange(of: theme) { _, theme in
            activeApp?.setTheme(InlineAppTheme(theme, fontSize: model.view.state.settings.discussionTextSize))
        }
        .onDisappear { if activeApp != nil { panel?.dismissApp() } }
        .task(id: removals.last?.token) {
            guard let removal = removals.last else { return }
            try? await Task.sleep(for: .seconds(max(0, removal.expiresAt.timeIntervalSinceNow)))
            if !Task.isCancelled { removals.removeAll { $0.expiresAt <= Date() } }
        }
        .task(id: Self.linkKey(all)) { await findPullRequests(all) }
        .task(id: all.filter { $0.kind == .note }.map(\.id)) {
            let notes = all.filter { $0.kind == .note }
            guard !notes.isEmpty else { notePaths = [:]; return }
            let projectRoot = RemoteHosts.shared.localModel?.state.settings.projectRoot ?? ""
            let found = await Task.detached {
                let vaults = LocalObsidianVaults(projectRoot: projectRoot, registered: GoalArtifact.obsidianVaults())
                return Dictionary(notes.compactMap { note in
                    note.destination.flatMap { FinderReveal.note($0, vaults: vaults) }.map { (note.id, $0.path) }
                }, uniquingKeysWith: { first, _ in first })
            }.value
            if !Task.isCancelled { notePaths = found }
        }
        .sheet(item: $editing) { ArtifactEditor(model: model, goalID: goal.id, artifact: $0) }
        .alert("Delete this worktree?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { artifact in
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete Folder", role: .destructive) { deleteFolder(artifact); deleting = nil }
        } message: { artifact in
            if let path = artifact.worktree {
                Text("This deletes the folder \(path), including changes that aren't committed. Its branch stays in the repository.")
            }
        }
        .disabled(deletingFolder)
        // Edit → Find (⌘F) filters the list here; Find Next/Previous have nothing to step through.
        .onReceive(NotificationCenter.default.publisher(for: .discussionFind)) { note in
            guard workspace.receivesRequests, note.object as? DiscussionFindOperation == .open else { return }
            if query == nil { query = "" }
            findFocused = true
        }
    }
    private func sectionHeading(_ title: String, count: Int) -> some View {
        Text("\(title) · \(count)")
            .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func row(_ artifact: GoalArtifact, all: [GoalArtifact]) -> some View {
        ArtifactRow(
            model: model, artifact: artifact, showing: activeApp?.ref.artifactID == artifact.id, related: related(artifact, in: all),
            path: artifact.worktree ?? notePaths[artifact.id] ?? (artifact.kind == .file ? artifact.destination?.path : nil),
            open: open, openEditor: openEditor, edit: { editing = artifact }, deleteFolder: { deleting = artifact },
            setFinished: { setFinished(artifact, $0) }, togglePin: { togglePin(artifact) }, remove: { remove(artifact) },
            remote: model.view.isRemote, listEditsDisabled: editingList || editsUnavailable != nil)
            .padding(.horizontal, 20).padding(.vertical, 6)
        Divider().padding(.leading, 48)
    }
    private func setFinished(_ artifact: GoalArtifact, _ finished: Bool) {
        let goalID = goal.id, revision = goal.revision
        if let host = model as? RemoteHost, artifact.kind == .app {
            editList { try await host.editAppArtifact(.init(goalID: goalID, artifactID: artifact.id, expectedRevision: revision, finished: finished)) }
            return
        }
        run { try model.setGoalArtifactsFinished(goalID, artifactIDs: [artifact.id], finished: finished, expectedRevision: revision, now: Date()) }
    }
    private func findBar(matches: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in artifacts", text: Binding(get: { query ?? "" }, set: { query = $0 }))
                .textFieldStyle(.plain).focused($findFocused)
                .onExitCommand { query = nil }
            if !(query ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                Text("\(matches) of \(total) artifacts").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button("Done") { query = nil }.help("Close search (Escape)")
        }
        .buttonStyle(.borderless).padding(.horizontal, 16).padding(.vertical, 6)
        .background(.bar).overlay(alignment: .bottom) { Divider() }
    }
    private static func heading(_ kind: GoalArtifact.Kind) -> String {
        switch kind {
        case .app: "Apps"
        case .worktree: "Worktrees"
        case .pullRequest: "Pull requests"
        case .link: "Links"
        case .note: "Obsidian notes"
        case .file: "Files"
        }
    }
    /// Changes when a worktree or pull request is added or removed, so pairs are looked up again.
    private static func linkKey(_ artifacts: [GoalArtifact]) -> [String] {
        artifacts.filter { $0.worktree != nil || $0.pullRequest != nil }.map(\.id).sorted()
    }
    private func findPullRequests(_ artifacts: [GoalArtifact]) async {
        let worktrees = artifacts.compactMap(\.worktree)
        let requests = artifacts.compactMap { artifact in artifact.pullRequest.map { (url: artifact.url, pullRequest: $0) } }
        guard !worktrees.isEmpty, !requests.isEmpty else { pullRequests = [:]; return }
        // git ls-remote asks the server for each pull request's head commit.
        let found = await Task.detached { GitWorktree.pullRequestLinks(worktrees: worktrees, pullRequests: requests) }.value
        if !Task.isCancelled { pullRequests = found }
    }
    /// A worktree's pull requests, or the worktrees a pull request was made from.
    private func related(_ artifact: GoalArtifact, in all: [GoalArtifact]) -> [GoalArtifact] {
        if let path = artifact.worktree { return (pullRequests[path] ?? []).compactMap { url in all.first { $0.url == url } } }
        guard artifact.pullRequest != nil else { return [] }
        return all.filter { $0.worktree.map { pullRequests[$0]?.contains(artifact.url) == true } ?? false }
    }
    private func open(_ artifact: GoalArtifact) {
        if artifact.kind == .app {
            guard let panel, let page = InlineAppPage.goal(model, goalID: goal.id, entries: [], artifact: artifact),
                  let app = page.apps.values.first, let snapshot = app.block.snapshot else {
                error = "This app is unavailable."
                return
            }
            if activeApp?.ref == app.ref, activeApp?.block == app.block { return }
            panel.select(.app(InlineAppController(ref: app.ref, block: app.block, snapshot: snapshot, page: page)))
            return
        }
        // A remote goal's file is on its host: open a read-only copy fetched from there.
        if let host = model as? RemoteHost, artifact.kind == .file {
            let goalID = goal.id
            Task {
                do { let file = try await host.fetchArtifact(goalID: goalID, artifact: artifact); if !NSWorkspace.shared.open(file) { error = "No app opens this file." } }
                catch { self.error = error.localizedDescription }
            }
            return
        }
        guard let url = artifact.destination else { error = "This link can't be opened."; return }
        if !LocalLinks.open(url) { error = "This file no longer exists." }
    }
    private func togglePin(_ artifact: GoalArtifact) {
        let goalID = goal.id, revision = goal.revision
        editList { try await model.setGoalArtifactPinned(goalID, artifactID: artifact.id, pinned: !artifact.isPinned, expectedRevision: revision) }
    }

    private func remove(_ artifact: GoalArtifact) {
        let goalID = goal.id, revision = goal.revision
        editList {
            let token = try await model.removeGoalArtifact(goalID, artifactID: artifact.id, expectedRevision: revision)
            removals.removeAll { $0.expiresAt <= Date() }
            removals.append(Removal(token: token))
        }
    }

    private func undo(_ removal: Removal) {
        let goalID = goal.id
        editList {
            try await model.undoGoalArtifactRemoval(goalID, token: removal.token)
            removals.removeAll { $0.token == removal.token || $0.expiresAt <= Date() }
        }
    }

    private func editList(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !editingList, editsUnavailable == nil else { return }
        editingList = true
        Task {
            defer { editingList = false }
            do { try await operation(); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    private func deleteFolder(_ artifact: GoalArtifact) {
        guard let path = artifact.worktree else { return }
        let goalID = goal.id, revision = goal.revision
        deletingFolder = true
        Task {
            // git can take a while on a large folder; keep it off the main thread.
            let result = await Task.detached { Result { try GitWorktree.remove(path) } }.value
            deletingFolder = false
            switch result {
            case .success:
                // Re-read the revision: the folder is gone even if the goal changed meanwhile.
                let current = workspaceView.goal(goalID)?.revision ?? revision
                run { try model.deleteGoalArtifact(goalID, artifactID: artifact.id, expectedRevision: current) }
            case .failure(let failure): error = "Couldn't delete the worktree: " + failure.localizedDescription
            }
        }
    }
    private func openEditor(_ path: String, _ command: String) {
        if let host = model as? RemoteHost, command == "code" {
            error = RemoteVSCode.open(host, path: path, directory: true)
            return
        }
        Task {
            // A launcher found only through the login shell waits for the shell to start.
            let result = await Task.detached { Result { try ExternalEditor.open(path, with: command) } }.value
            switch result {
            case .success: error = nil
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }
    private func run(_ operation: () throws -> Void) { do { try operation(); error = nil } catch { self.error = error.localizedDescription } }
}

private struct ArtifactRow: View {
    let model: any WorkspaceHost
    let artifact: GoalArtifact
    let showing: Bool
    /// For a worktree, its pull requests; for a pull request, its worktrees (#171).
    let related: [GoalArtifact]
    /// What Copy Path copies: a worktree's folder, a local file, or a note's file when found in an Obsidian vault.
    let path: String?
    let open: (GoalArtifact) -> Void
    let openEditor: (_ path: String, _ command: String) -> Void
    let edit: () -> Void
    let deleteFolder: () -> Void
    let setFinished: (Bool) -> Void
    let togglePin: () -> Void
    let remove: () -> Void
    /// A remote worktree's path is on its host.
    let remote: Bool
    let listEditsDisabled: Bool
    @State private var hovered = false

    /// Links in the description need their own click targets, separate from the row.
    private var hasInlineLinks: Bool {
        guard let detail = artifact.detail else { return false }
        let text = LedgerMarkdown.attributedInline(detail)
        if !text.goalMentions.isEmpty { return true }
        return !remote && text.runs.contains { run in
            guard let url = run.link, url.isFileURL else { return false }
            return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }
    private var pinTitle: String { artifact.isPinned ? "Unpin" : "Pin" }
    private var removeTitle: String { artifact.kind == .app ? "Remove" : artifact.worktree == nil ? "Delete" : "Remove from List" }
    var body: some View {
        let linked = hasInlineLinks
        let details = details(linked: linked)
        HStack(alignment: .top, spacing: 12) {
            if artifact.worktree != nil { details }
            else if linked {
                details.contentShape(Rectangle()).onTapGesture { open(artifact) }
                    .accessibilityElement(children: .contain).accessibilityAction { open(artifact) }
            } else {
                Button { open(artifact) } label: { details.contentShape(Rectangle()) }.buttonStyle(.plain)
                    .help(artifact.kind == .app ? "Open in Panel" : remote && artifact.kind == .file ? "Open a read-only copy of the host's file" : artifact.destination?.absoluteString ?? "This link can't be opened")
            }
            if let path = artifact.worktree ?? related.first?.worktree {
                HStack(spacing: 6) {
                    if artifact.worktree != nil {
                        ForEach(related) { request in
                            Button(related.count == 1 ? "Open PR" : "Open PR #\(request.pullRequest?.number ?? 0)") { open(request) }
                                .help(request.destination?.absoluteString ?? request.url)
                        }
                    }
                    if !remote {
                        Button("Open in IDEA") { openEditor(path, "idea") }
                    }
                    if !remote || artifact.worktree != nil {
                        Button("Open in VS Code") { openEditor(path, "code") }
                    }
                    Button("Copy Path") { copy(path) }
                }
                .controlSize(.small).fixedSize()
                .help(artifact.worktree == nil ? "Worktree " + path : "")
            }
            HStack(spacing: 4) {
                Button(pinTitle, systemImage: artifact.isPinned ? "pin.fill" : "pin", action: togglePin)
                    .help(pinTitle)
                    .opacity(hovered || artifact.isPinned ? 1 : 0)
                    .allowsHitTesting(hovered || artifact.isPinned)
                    .accessibilityHidden(!hovered && !artifact.isPinned)
                Button(removeTitle, systemImage: "xmark", action: remove)
                    .help(artifact.worktree == nil ? "Delete from this goal" : "Remove from List · Keep folder")
                    .opacity(hovered ? 1 : 0)
                    .allowsHitTesting(hovered)
                    .accessibilityHidden(!hovered)
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
            .disabled(listEditsDisabled)
            Menu {
                actions
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Artifact actions").accessibilityLabel("Artifact actions")
        }
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(showing ? Color.accentColor.opacity(0.1) : .clear))
        // The whole row, including the gap beside a worktree's title, opens the menu.
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu { actions }
    }
    @ViewBuilder private var actions: some View {
        FinderReveal.button(FinderReveal.artifact(artifact, remote: remote, notePath: path))
        if let link = artifact.copyableLink { Button("Copy Link") { copy(link) } }
        if let path { Button("Copy Path") { copy(path) } }
        Divider()
        Button(pinTitle, action: togglePin).disabled(listEditsDisabled)
        Button(removeTitle, action: remove).disabled(listEditsDisabled)
        if !remote || artifact.kind == .app && (model as? RemoteHost)?.hello?.supports(.artifactsApps) == true {
            Divider()
            Button(artifact.isFinished ? "Mark as Unfinished" : "Mark as Finished") { setFinished(!artifact.isFinished) }
                .disabled(remote && listEditsDisabled)
            Button("Edit…", action: edit).disabled(remote && listEditsDisabled)
            if artifact.worktree != nil {
                Button("Delete Worktree…", role: .destructive, action: deleteFolder)
            }
        }
    }
    private func copy(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    private func details(linked: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(artifact.title).font(.headline)
                    if artifact.kind == .app {
                        Text(showing ? "Showing in Panel" : "Open in Panel").font(.callout.weight(.medium)).foregroundStyle(Color.accentColor)
                    }
                }
                Text(artifact.displayLink ?? artifact.url + " (invalid link)").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let detail = artifact.detail {
                    Group { if linked { GoalMentionText(detail, model: model) } else { Text(detail) } }
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                        .environment(\.openURL, OpenURLAction { url in
                            if !ReviewLinks.open(url), let safe = LedgerMarkdown.linkURL(url.absoluteString) { LocalLinks.open(safe) }
                            return .handled
                        })
                }
                if let time = timeLine { Text(time).font(.caption).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    /// Sections are sorted by when entries were added, so show that time, and the last change if later.
    private var timeLine: String? {
        func format(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
        let line: String? = switch (artifact.addedAt, artifact.updatedAt) {
        case let (added?, updated?) where updated > added: "Added \(format(added)) · updated \(format(updated))"
        case let (added?, _): "Added " + format(added)
        case let (nil, updated?): "Updated " + format(updated)
        default: nil
        }
        guard let finished = artifact.finishedAt else { return line }
        return (line.map { $0 + " · " } ?? "") + "finished " + format(finished)
    }
    private var icon: String {
        switch artifact.kind {
        case .app: "app"
        case .worktree: "arrow.triangle.branch"
        case .pullRequest: "arrow.triangle.pull"
        case .link: "link"
        case .note: "doc.text"
        case .file: "doc"
        }
    }
}

private struct ArtifactEditor: View {
    @Environment(\.workspaceTheme) private var theme
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goalID: String
    let artifact: GoalArtifact
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var link = ""
    @State private var detail = ""
    @State private var saving = false
    @State private var error: String?
    var body: some View {
        Form {
            TextField("Name", text: $title)
            if artifact.kind != .app { TextField(artifact.worktree == nil ? "Link" : "Worktree path", text: $link) }
            TextField("Description", text: $detail, axis: .vertical).lineLimit(2...6)
            if let error { Text(error).foregroundStyle(theme.dangerColor) }
        }
        .formStyle(.grouped).frame(width: 480)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let revision = workspaceView.goal(goalID)?.revision ?? -1
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            if let host = model as? RemoteHost {
                                try await host.editAppArtifact(.init(goalID: goalID, artifactID: artifact.id, expectedRevision: revision, title: title, detail: detail))
                            } else {
                                try model.editGoalArtifact(goalID, artifactID: artifact.id, title: title, link: link, detail: detail, expectedRevision: revision)
                            }
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction).disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { title = artifact.title; link = artifact.worktree ?? artifact.url; detail = artifact.detail ?? "" }
    }
}
