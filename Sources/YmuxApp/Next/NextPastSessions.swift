import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// What a page's Past Sessions tab (#479) shows in this window: the saved conversations, the
/// search, and the one being read. It outlives the tab, so a look at the discussion doesn't lose
/// the place. The messages themselves are only loaded for the conversation being read.
@MainActor final class PastSessionsBrowser: ObservableObject {
    struct Reading: Equatable {
        let session: PastSession
        /// The search that found it, which its find bar opens with.
        var find: LedgerFind?
    }
    /// Conversations about to be deleted, which the alert asks about.
    struct Deletion { let sessions: [PastSession]; var before: Date? }
    let kind: SessionDiscussionKind
    /// Newest first; nil until they're loaded.
    @Published private(set) var sessions: [PastSession]?
    @Published var query = ""
    /// What the search found; nil when there's no search.
    @Published private(set) var matches: [PastSessionMatch]?
    @Published private(set) var searching = false
    @Published var selected: String?
    @Published var reading: Reading?
    @Published var deleting: Deletion?
    private(set) var restoredID: String?
    @Published private(set) var restoring: String?
    @Published private(set) var importing = false
    @Published private(set) var error: String?
    init(_ kind: SessionDiscussionKind) { self.kind = kind }

    struct Row: Identifiable { let session: PastSession; let match: PastSessionMatch?; var id: String { session.id } }
    var rows: [Row] {
        guard let sessions else { return [] }
        guard let matches else { return sessions.map { Row(session: $0, match: nil) } }
        let found = Dictionary(matches.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return sessions.compactMap { session in found[session.id].map { Row(session: session, match: $0) } }
    }
    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load(_ model: any WorkspaceHost) async {
        do {
            let loaded = try await model.pastSessions(kind)
            if loaded != sessions { sessions = loaded }
            error = nil
            if let reading, !loaded.contains(where: { $0.id == reading.session.id }) { self.reading = nil }
        } catch { self.error = error.localizedDescription; if sessions == nil { sessions = [] } }
    }
    /// Conversations from before ymux kept them, read once from the agents' own transcripts.
    /// It finishes even when the tab is left.
    func importEarlier(_ model: any WorkspaceHost) {
        guard !importing else { return }
        importing = true
        Task { await model.importEarlierSessions(kind); importing = false }
    }
    /// Looks through the saved messages shortly after a keystroke; a newer query cancels it.
    func search(_ model: any WorkspaceHost) async {
        let text = searchText
        guard !text.isEmpty else { matches = nil; searching = false; return }
        searching = true
        do {
            try await Task.sleep(for: .milliseconds(120))
            let found = try await model.searchPastSessions(kind, query: text)
            guard !Task.isCancelled, text == searchText else { return }
            matches = found; error = nil
        } catch { if Task.isCancelled { return }; self.error = error.localizedDescription }
        searching = false
    }
    func move(_ offset: Int) {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return }
        let position = selected.flatMap { ids.firstIndex(of: $0) }.map { $0 + offset } ?? (offset > 0 ? 0 : ids.count - 1)
        selected = ids[max(0, min(ids.count - 1, position))]
    }
    func read(_ row: Row) {
        selected = row.id
        reading = Reading(session: row.session, find: row.match?.entryID.map { LedgerFind(query: searchText, entryID: $0) })
    }
    /// Return in the list or its search field: the selected conversation, or the first one found.
    func readSelected() {
        let rows = rows
        if let row = rows.first(where: { $0.id == selected }) ?? (matches == nil ? nil : rows.first) { read(row) }
    }
    func restore(_ id: String, _ model: any WorkspaceHost) async throws {
        guard restoring == nil else { return }
        restoring = id; defer { restoring = nil }
        try await model.restorePastSession(id)
        restoredID = model.view.quickChats.first { model.view.discussionForQuickChat($0.id)?.conversationID == id }?.id
        reading = nil; selected = nil; query = ""
    }
}

/// Each host has its own search, selection and past-session reader.
@MainActor final class PastSessionsBrowsers {
    let goalManager = PastSessionsBrowser(.goalManager)
    private var chats: [String: PastSessionsBrowser] = [:]
    func quickChat(on host: String?) -> PastSessionsBrowser {
        let key = host ?? ""
        if let browser = chats[key] { return browser }
        let browser = PastSessionsBrowser(.quickChat)
        chats[key] = browser
        return browser
    }
}

/// The goal manager's and quick chat's Past Sessions tab (#479): the conversations that Clear
/// and each new start put away, with search, and the one picked from them to read or restore.
struct NextPastSessions: View {
    @LiveModel var model: any WorkspaceHost
    @ObservedObject var browser: PastSessionsBrowser
    /// The restored conversation is the current one now: show it.
    let restored: () -> Void
    var managerID: String? = nil
    @State private var revision = 0
    private struct Search: Equatable { let query: String, revision: Int }

    var body: some View {
        Group {
            if let reading = browser.reading {
                PastSessionReader(model: model, browser: browser, reading: reading, managerID: managerID, restore: { restore(reading.session) }, delete: { browser.deleting = .init(sessions: [reading.session]) })
                    .id(reading.session.id)
            } else {
                PastSessionList(model: model, browser: browser, restore: restore, delete: { browser.deleting = .init(sessions: $0, before: $1) })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await browser.load(model)
            browser.importEarlier(model)
        }
        .task(id: Search(query: browser.query, revision: revision)) { await browser.search(model) }
        .onReceive(NotificationCenter.default.publisher(for: .pastSessionsChanged)) { _ in
            Task { await browser.load(model); revision += 1 }
        }
        .alert(deletionTitle, isPresented: Binding(get: { browser.deleting != nil }, set: { if !$0 { browser.deleting = nil } }), presenting: browser.deleting) { deletion in
            Button("Delete", role: .destructive) {
                model.ui.perform { try await model.deletePastSessions(deletion.sessions.map(\.id), kind: browser.kind) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { deletion in
            if let before = deletion.before {
                Text("They were last used before \(before.formatted(date: .long, time: .omitted)). Their attachments are deleted too. You can't undo this.")
            } else { Text("“\(deletion.sessions.first?.title ?? "")” and its attachments will be deleted. You can't undo this.") }
        }
    }
    private var deletionTitle: String {
        let count = browser.deleting?.sessions.count ?? 1
        return count == 1 ? "Delete this conversation?" : "Delete \(count) conversations?"
    }
    private func restore(_ session: PastSession) {
        model.ui.perform { try await browser.restore(session.id, model); restored() }
    }
}

private struct PastSessionList: View {
    @LiveModel var model: any WorkspaceHost
    @ObservedObject var browser: PastSessionsBrowser
    let restore: (PastSession) -> Void
    let delete: ([PastSession], Date?) -> Void
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    private enum Field { case search, list }
    @FocusState private var focus: Field?

    var body: some View {
        let rows = browser.rows, blocker = model.restoreBlocker(browser.kind)
        VStack(spacing: 0) {
            searchBar(found: rows.count)
            if browser.sessions == nil { Spacer() }
            else if rows.isEmpty { empty.frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { list(rows, blocker: blocker) }
            if let sessions = browser.sessions, !sessions.isEmpty { footer(sessions) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .discussionFind)) { note in
            if workspace.receivesRequests, note.object as? DiscussionFindOperation == .open { focus = .search }
        }
        .onAppear { DispatchQueue.main.async { if focus == nil { focus = .list } } }
        .onChange(of: browser.query) { _, _ in browser.selected = nil }
    }

    private func searchBar(found: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search past sessions", text: $browser.query).textFieldStyle(.plain).focused($focus, equals: .search)
                .onSubmit { browser.readSelected() }
                .onKeyPress(.upArrow) { browser.move(-1); return .handled }
                .onKeyPress(.downArrow) { browser.move(1); return .handled }
                .onExitCommand { if browser.query.isEmpty { focus = .list } else { browser.query = "" } }
            if browser.matches != nil, found > 0 {
                Text("\(found) found").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            if !browser.query.isEmpty {
                Button { browser.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear search (Escape)").accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func list(_ rows: [PastSessionsBrowser.Row], blocker: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(rows) { row in
                        PastSessionRow(row: row, showsProject: browser.kind == .quickChat, selected: browser.selected == row.id,
                                       open: { browser.read(row) }, restore: { restore(row.session) }, delete: { delete([row.session], nil) },
                                       blocker: browser.restoring == nil ? blocker : "Restoring…")
                    }
                }.padding(8)
            }
            .focusable().focusEffectDisabled().focused($focus, equals: .list)
            .onKeyPress(.upArrow) { browser.move(-1); return .handled }
            .onKeyPress(.downArrow) { browser.move(1); return .handled }
            .onKeyPress(.return) { browser.readSelected(); return .handled }
            .onDeleteCommand { if let row = rows.first(where: { $0.id == browser.selected }) { delete([row.session], nil) } }
            .accessibilityLabel("Past sessions")
            .onChange(of: browser.selected) { _, id in if let id { proxy.scrollTo(id) } }
            .onAppear { if let id = browser.selected { proxy.scrollTo(id, anchor: .center) } }
        }
    }

    @ViewBuilder private var empty: some View {
        if let error = browser.error {
            ContentUnavailableView { Label("Can't read past sessions", systemImage: "exclamationmark.triangle") } description: { Text(error) }
        } else if browser.sessions?.isEmpty == false {
            ContentUnavailableView.search(text: browser.query)
        } else if browser.importing {
            VStack(spacing: 10) { ProgressView().controlSize(.small); Text("Looking for earlier conversations…").foregroundStyle(.secondary) }
        } else {
            ContentUnavailableView {
                Label("No past sessions", systemImage: "clock.arrow.circlepath")
            } description: { Text("A conversation you clear is kept here.") }
        }
    }

    private func footer(_ sessions: [PastSession]) -> some View {
        HStack(spacing: 8) {
            Text("\(sessions.count) \(sessions.count == 1 ? "session" : "sessions") · \(ByteCountFormatter.string(fromByteCount: Int64(sessions.reduce(0) { $0 + $1.bytes }), countStyle: .file))")
                .foregroundStyle(.secondary).help("Kept until you delete them")
            if browser.importing { ProgressView().controlSize(.mini).help("Looking for earlier conversations") }
            Spacer()
            Menu("Delete Older Than…") {
                ForEach(Age.allCases, id: \.self) { age in
                    let before = age.date, old = sessions.filter { $0.lastUsedAt < before }
                    Button("\(age.rawValue) (\(old.count))") { delete(old, before) }.disabled(old.isEmpty)
                }
            }
            .menuStyle(.borderlessButton).fixedSize().tint(.secondary).fontWeight(.regular).help("Past sessions are kept until you delete them")
        }
        .font(.callout).padding(.horizontal, 20).padding(.vertical, 7)
        .overlay(alignment: .top) { Divider() }
    }
    private enum Age: String, CaseIterable {
        case month = "1 Month", quarter = "3 Months", year = "1 Year"
        var date: Date {
            let calendar = Calendar.current, now = Date()
            return (self == .year ? calendar.date(byAdding: .year, value: -1, to: now) : calendar.date(byAdding: .month, value: self == .month ? -1 : -3, to: now)) ?? .distantPast
        }
    }
}

private struct PastSessionRow: View {
    let row: PastSessionsBrowser.Row
    let showsProject: Bool
    let selected: Bool
    let open: () -> Void, restore: () -> Void, delete: () -> Void
    let blocker: String?
    @Environment(\.workspaceTheme) private var theme
    @State private var hovered = false

    var body: some View {
        let session = row.session, detail = session.detail(project: showsProject)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(session.title).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(session.lastUsedAt.formatted(Self.day(session.lastUsedAt))).font(.callout).foregroundStyle(.secondary).fixedSize()
                        .help(session.lastUsedAt.formatted(date: .complete, time: .shortened))
                }
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                // The title already shows what a match in it would.
                if let found = row.match?.excerpt, found.text != session.title {
                    (Text(found.before) + Text(found.match).bold().foregroundColor(theme.textColor) + Text(found.after))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? theme.selectionColor : hovered ? theme.selectionColor.opacity(0.45) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open", action: open)
            Button("Restore", action: restore).disabled(blocker != nil)
            if let blocker { Text(blocker) }
            Divider()
            Button("Delete…", role: .destructive, action: delete)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.title)
        .accessibilityValue([session.lastUsedAt.formatted(date: .long, time: .shortened), detail, row.match?.excerpt?.text].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, open)
        .accessibilityAction(named: "Restore", restore)
        .accessibilityAction(named: "Delete", delete)
    }
    /// The time today, else the day, with its year when that's not this one.
    private static func day(_ date: Date) -> Date.FormatStyle {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return .dateTime.hour().minute() }
        return calendar.isDate(date, equalTo: Date(), toGranularity: .year) ? .dateTime.month(.abbreviated).day() : .dateTime.year().month(.abbreviated).day()
    }
}

private extension PastSession {
    func detail(project: Bool) -> String {
        [model.map { $0.effort.isEmpty ? $0.model : $0.shortLabel } ?? provider.title, project ? projectName : nil, "\(messages) \(messages == 1 ? "message" : "messages")",
         fromTranscript == true ? "from transcript" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One past conversation, drawn as the current one is, without a reply box.
private struct PastSessionReader: View {
    @LiveModel var model: any WorkspaceHost
    @ObservedObject var browser: PastSessionsBrowser
    let reading: PastSessionsBrowser.Reading
    let managerID: String?
    let restore: () -> Void, delete: () -> Void
    @Environment(\.workspaceTheme) private var theme
    @State private var entries: [GoalLedgerEntry]?
    @State private var error: String?
    /// Why it can't be continued, once that has been looked up.
    @State private var checked: Checked?
    @State private var shown = 30
    @State private var focus: String?
    private struct Checked { let problem: String? }
    /// What the answer depends on, besides the transcript.
    private struct Conditions: Equatable { let models: [ModelChoice]; let projects: [String]; let project: String? }
    private var session: PastSession { reading.session }

    var body: some View {
        let view = model.view, blocker = model.restoreBlocker(session.kind)
        VStack(spacing: 0) {
            header(blocker: blocker)
            if let entries {
                SessionDiscussion(model: model, label: session.kind == .goalManager ? "Goal manager" : "Quick chat",
                                  threadID: session.kind == .goalManager ? NextThreadHTML.managerThreadID : NextThreadHTML.quickChatThreadID,
                                  entries: entries, identity: "past-" + session.id, brief: brief, showsModel: session.kind == .goalManager,
                                  attachments: session.kind, shown: $shown, focus: $focus, opening: reading.find,
                                  apps: InlineAppPage.session(model, surface: session.kind == .goalManager ? .manager : .quickChat, entries: entries,
                                                              draftKey: session.kind == .goalManager ? managerDraftKey(managerID ?? session.sessionID) : quickChatDraftKey(managerID, host: (model as? RemoteHost)?.config.id),
                                                              send: { _ in throw YmuxError.message("Restore this conversation to send to it.") }))
            } else if let error {
                ContentUnavailableView { Label("Can't read this conversation", systemImage: "exclamationmark.triangle") } description: { Text(error) }
            } else { Spacer() }
        }
        .task {
            do {
                // Signed as they were: the session that wrote them may be called something else now.
                entries = try await model.pastSessionEntries(session.id).map { entry in
                    var entry = entry
                    if entry.authorID != "human", entry.authorID != "ymux" { entry.authorID = "past" }
                    return entry
                }
            } catch { self.error = error.localizedDescription }
        }
        .task(id: Conditions(models: view.availableModelChoices, projects: view.projects.map(\.id), project: view.state.settings.metaProject)) {
            let problem = await model.restoreProblem(session)
            if !Task.isCancelled { checked = Checked(problem: problem) }
        }
    }
    private func header(blocker: String?) -> some View {
        let restoring = browser.restoring == session.id, reason = checked?.problem ?? blocker
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button { browser.reading = nil } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless).help("Back to past sessions (Escape)").accessibilityLabel("Back to past sessions")
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.title).font(.headline).lineLimit(1).help(session.title)
                    Text(session.detail(project: session.kind == .quickChat)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if restoring { ProgressView().controlSize(.small).accessibilityLabel("Restoring") }
                Button(action: delete) { Image(systemName: "trash") }.buttonStyle(.borderless).disabled(restoring)
                    .help("Delete this conversation…").accessibilityLabel("Delete conversation")
                Button("Restore", action: restore).buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(checked == nil || reason != nil || browser.restoring != nil)
                    .help(reason ?? "Continue this conversation. The current one moves to Past Sessions.")
            }
            if let reason, !restoring {
                Text("Can't restore: " + reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 20)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
    }
    /// The thread's opening card: when it was, and what a transcript doesn't have.
    private var brief: String {
        let start = session.startedAt.formatted(date: .long, time: .shortened)
        let end = session.lastUsedAt.formatted(date: Calendar.current.isDate(session.startedAt, inSameDayAs: session.lastUsedAt) ? .omitted : .long, time: .shortened)
        return "\(start) to \(end)." + (session.fromTranscript == true ? " Read from the agent's transcript, because ymux didn't keep conversations then. Attachments aren't included." : "")
    }
}
