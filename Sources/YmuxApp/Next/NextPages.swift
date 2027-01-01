import YmuxProtocol
import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// The tabs of the goal manager's page; quick chat's has the first two.
enum ConversationTab: String, CaseIterable {
    case discussion = "Discussion", pastSessions = "Past Sessions", routing = "Routing"
    static func all(_ kind: SessionDiscussionKind) -> [ConversationTab] { kind == .goalManager ? allCases : [.discussion, .pastSessions] }
}

/// The goal manager's page (#280), laid out as a goal's: the discussion with its reply
/// box, with its past conversations (#479) and the routing instructions as more tabs in the
/// toolbar. Its terminal stays in the agent panel. The ⋯ menu always offers Clear.
struct NextManagerPage: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let conversationID: String?
    @Binding var tab: ConversationTab
    let past: PastSessionsBrowser
    let clear: () async throws -> Void
    let restored: () -> Void
    @State private var shown = 30
    @State private var discussionFocus: String?
    var body: some View {
        let manager = workspaceView.goalManager(conversationID)
        let discussion = manager.flatMap { workspaceView.discussionForManager($0.id) }
        Group {
            if let manager {
                VStack(spacing: 0) {
                    switch tab {
                    case .discussion:
                        let entries = discussion?.entries ?? []
                        SessionDiscussion(model: model, label: "Goal manager", threadID: NextThreadHTML.managerThreadID + "-" + manager.id, entries: entries,
                                          identity: "goal-manager-\(manager.id)-\(discussion?.clears ?? 0)", brief: brief(for: manager), showsModel: true,
                                          attachments: .goalManager, shown: $shown, focus: $discussionFocus,
                                          apps: InlineAppPage.session(model, surface: .manager, entries: entries, draftKey: managerDraftKey(manager.id), send: { _ = try await model.messageGoalManager($0, conversationID: manager.id) }))
                        Divider()
                    case .pastSessions:
                        NextPastSessions(model: model, browser: past, restored: restored, managerID: manager.id)
                    case .routing:
                        ScrollView {
                            GoalRoutingEditor(model: model).padding(.horizontal, 24).padding(.vertical, 18)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    let managerApprovals = workspaceView.attention.filter { $0.sessionID == manager.id && $0.card != nil }
                    if !managerApprovals.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(managerApprovals) { req in
                                AttentionView(model: model, request: req)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        Divider()
                    }
                    DiscussionComposer(model: model, label: "Message the goal manager", draftKey: managerDraftKey(manager.id), attachments: .goalManager,
                                       working: manager.activeTurn != nil, sendBlocker: model.discussionSendBlocker(manager.provider),
                                       clear: clear, send: { try await model.messageGoalManager($0, conversationID: manager.id) },
                                       editorVisible: tab == .discussion, revealEditor: { tab = .discussion }) {
                        (Text("To: ").foregroundColor(.secondary) + Text(workspaceView.managerLabel(manager.id)))
                            .lineLimit(1).help(workspaceView.managerLabel(manager.id))
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No goal manager", systemImage: "sparkles")
                } description: {
                    Text("The goal manager routes requests across projects: it can create projects and goals and set up their lead agents.")
                } actions: {
                    Button("Set Up the Goal Manager…") { NSApp.sendAction(Selector(("newManager")), to: nil, from: nil) }
                        .buttonStyle(.borderedProminent).disabled(!model.view.canStartAnyWork)
                }
            }
        }
        .onChange(of: discussion?.clears) { _, _ in shown = 30; discussionFocus = nil }
        .onChange(of: manager?.id) { _, _ in shown = 30; discussionFocus = nil }
        // Looking at the page reads the manager's answers, as opening a goal does.
        .onAppear { if tab == .discussion { model.markManagerDiscussionSeen(conversationID: manager?.id) } }
        .onChange(of: tab) { _, tab in if tab == .discussion { model.markManagerDiscussionSeen(conversationID: manager?.id) } }
        .onChange(of: discussion?.unseenAt) { _, unseen in if unseen != nil, tab == .discussion { model.markManagerDiscussionSeen(conversationID: manager?.id) } }
    }
    /// The thread's opening card, where a goal's shows its description.
    private func brief(for manager: Session) -> String {
        let intro = manager.isNewManagerConversation
            ? "***NEW CONVERSATION*** · This goal manager has the same tools and goals as your other conversations. Its name comes from your first message. Rename it from the sidebar."
            : "Routes your requests across projects: it creates goals and sets up their lead agents."
        if manager.id == workspaceView.topManager?.id {
            return intro + " **Clear conversation** in the toolbar starts it over and keeps this one in Past Sessions."
        }
        return intro + " **Close conversation** in the toolbar removes this row and keeps any messages in Past Sessions."
    }
}

/// The goal manager's ⋯ menu: its terminal, and Clear, which says why it can't run now.
struct ManagerMenu: View {
    @LiveModel var model: any WorkspaceHost
    let manager: Session
    let clearBlocker: String?
    let clear: () -> Void
    let action: (WorkspaceAction) -> Void
    var sidebar = false
    var body: some View {
        if sidebar {
            Button("Rename…") { action(.renameManager(manager.id)) }
            Button("Show in Panel") { action(.managerInPanel(manager.id)) }.keyboardShortcut(Shortcuts.button(.showManager))
        } else {
            Button("Show Terminal") { model.ui.openConversation(manager.id) }
            if manager.activeTurn != nil {
                Button("Stop") { model.ui.perform { try await model.interrupt(manager.id) } }
            }
        }
        // Only the Workspace menu owns ⌘T. This menu can belong to a different sidebar row.
        Button("New Conversation") { action(.newManagerConversation) }
        Divider()
        Button("Clear Conversation", action: clear).disabled(clearBlocker != nil)
        if let clearBlocker { Text(clearBlocker) }
        if model.view.goalManagers.count > 1 {
            // Only the page is the shortcut's target. A sidebar menu can belong to a different row.
            // Leave the key itself to the menu bar so it can switch back to Window → Close.
            Button(sidebar ? "Close Conversation" : Shortcuts.help("Close Conversation", .closeManagerConversation)) {
                model.ui.perform { try await model.closeManagerConversation(manager.id) }
            }
        }
    }
}

@MainActor extension WorkspaceHost {
    /// Use the same readiness check for the button, its explanation and dictation.
    func discussionSendBlocker(_ provider: AgentProvider) -> String? {
        if let remote = self as? RemoteHost, remote.link != .connected {
            return remote.reachability == .connecting ? "Connecting to \(remote.config.name)…" : "\(remote.config.name) is offline. Reconnect to send."
        }
        guard !view.canStartWork(provider: provider) else { return nil }
        if view.busy { return "The host is busy. Try again in a moment." }
        if provider == .codex {
            return view.hostDraining ? "Codex is restarting. Wait for it to reconnect." : "Codex is disconnected. Reconnect to send."
        }
        if provider == .agy, let problem = view.host.agyProblem { return problem }
        return "\(provider.title) is unavailable on this host. Check its installation or choose another model."
    }

    func quickChatSendBlocker(conversationID: String?) -> String? {
        let chat = view.quickChat(conversationID)
        if conversationID != nil && chat == nil { return "This quick chat is closed. Choose another conversation." }
        if chat == nil && view.quickChatProject == nil { return "Choose a project for quick chat before sending." }
        return discussionSendBlocker(chat?.provider ?? view.quickChatProvider)
    }
}

/// The reply box of the goal manager's (#280) and quick chat's (#303) pages, laid out as a
/// goal's (`NextComposer`): a message goes to the agent as a new turn, or steers the turn it's
/// working on. `leading` fills the row under the editor where a goal's box has its To: menu
/// (the manager's recipient, quick chat's project and model chips). The draft is kept until
/// the message is sent. Pasted, dropped and attached files go to the discussion's own folder
/// (`attachments`, #325), and the agent gets their paths with the message.
struct DiscussionComposer<Leading: View>: View {
    @LiveModel var model: any WorkspaceHost
    @Environment(\.workspaceTheme) private var theme
    let label: String
    let attachments: SessionDiscussionKind
    let working: Bool
    let sendBlocker: String?
    let clear: () async throws -> Void
    let send: (String) async throws -> Void
    let editorVisible: Bool
    let revealEditor: () -> Void
    let horizontalPadding: CGFloat
    let leading: Leading
    @State private var state = ComposerState(recognizesClearCommand: true)
    @State private var focused = false
    @State private var holdsLayout = false
    @State private var preview = false
    @State private var importing = false
    @State private var error: String?
    @State private var showingEditor = false
    @AppStorage private var draft: String
    private let draftKey: String
    @State private var draftSave = ComposerDraftSave()
    /// Shared with the goals' reply boxes.
    @AppStorage("nextComposerHeight") private var editorHeight = NextComposer.defaultHeight
    @State private var resizeStart: Double?
    init(model: any WorkspaceHost, label: String, draftKey: String, attachments: SessionDiscussionKind, working: Bool, sendBlocker: String?, clear: @escaping () async throws -> Void, send: @escaping (String) async throws -> Void, editorVisible: Bool = true, revealEditor: @escaping () -> Void = {}, horizontalPadding: CGFloat = 16, @ViewBuilder leading: () -> Leading) {
        _model = LiveModel(wrappedValue: model)
        self.label = label; self.attachments = attachments; self.working = working; self.sendBlocker = sendBlocker; self.send = send; self.leading = leading()
        self.clear = clear; self.editorVisible = editorVisible; self.revealEditor = revealEditor; self.horizontalPadding = horizontalPadding
        _draft = AppStorage(wrappedValue: "", draftKey); self.draftKey = draftKey
    }
    private var fontSize: Double { model.view.state.settings.discussionTextSize }
    var body: some View {
        Group {
            if editorVisible { editor }
            else {
                Color.clear.frame(height: 0).accessibilityHidden(true)
                    .keyboardRegion(.reply, outline: false, sendDictation: { submit(dictated: $0) })
            }
        }
        .onAppear { if state.text != draft { state.replace(draft) } }
        .onDisappear { draftSave.flush() }
        // An inline app's Put in Reply Box (#356) wrote the draft.
        .onReceive(NotificationCenter.default.publisher(for: .composerReload)) { note in
            if note.object as? String == draftKey, let saved = UserDefaults.standard.string(forKey: draftKey), saved != state.text { state.replace(saved); focused = true }
        }
    }
    private var editor: some View {
        let expanded = focused || holdsLayout || !state.isEmpty || preview
        let blocker = state.isClearCommand ? nil : state.textBlocker ?? sendBlocker
        return VStack(alignment: .leading, spacing: 6) {
            if expanded { resizeGrip }
            ZStack(alignment: .topLeading) {
                if preview {
                    LedgerWebView(html: NextThreadHTML.preview(state.text, theme: theme, fontSize: fontSize), assetDirectory: model.discussionAttachmentDirectory(attachments), identity: label + "-preview", entryCount: 0, mentionHost: model, onAction: { _, _, _ in })
                } else {
                    ComposerEditor(state: state, focused: $focused, holdsLayout: $holdsLayout, fontSize: fontSize, label: label, changed: { error = nil; draftSave.schedule(state, key: draftKey) }, attachmentPaste: { paste in
                        do { let result = try model.importDiscussionPasteboard(attachments, pasteboard: paste.board, reply: paste.reply); error = nil; return result }
                        catch { self.error = error.localizedDescription; throw error }
                    })
                    if state.isEmpty {
                        Text(label + "…").font(.system(size: fontSize)).foregroundStyle(.tertiary).padding(.leading, 10).padding(.top, 6).allowsHitTesting(false)
                    }
                }
            }
            .frame(height: expanded ? editorHeight : max(30, fontSize * 1.4 + 10))
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
            .overlay(ReplyBoxBorder(focused: focused))
            .keyboardRegion(.reply, outline: false, sendDictation: { submit(dictated: $0) })
            .animation(.easeOut(duration: 0.15), value: expanded)
            if let message = error ?? (state.isEmpty ? nil : blocker) {
                Text(message).font(.caption).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("discussion-send-error")
            }
            HStack(spacing: 10) {
                leading
                Spacer()
                Toggle(isOn: $preview) { Image(systemName: "eye") }.toggleStyle(.button).buttonStyle(.borderless).help("Preview Markdown").disabled(state.isEmpty && !preview)
                Button { importing = true } label: { Image(systemName: "paperclip") }.buttonStyle(.borderless).help("Attach files")
                    .disabled(model.discussionAttachmentDirectory(attachments) == nil)
                let title = working ? "Steer" : "Send"
                Button(title) { submit() }
                    .keyboardShortcut(focused ? Shortcuts.button(.send) : nil)
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .accessibilityIdentifier("discussion-send")
                    .disabled(blocker != nil)
                    .help(blocker ?? Shortcuts.help(title, .send))
            }.font(.callout)
        }
        .padding(.horizontal, horizontalPadding).padding(.vertical, 10)
        .onAppear { showingEditor = true }
        .onDisappear { showingEditor = false }
        // A dictation app's paste (#428): insert without sending, or send after a normal paste.
        .onReceive(NotificationCenter.default.publisher(for: .composerDictation)) { note in
            guard let delivery = note.object as? DictationDelivery, state.attachmentEditor.owns(delivery.editor) else { return }
            if let text = delivery.text { _ = state.attachmentEditor.insertAtCursor(text) }
            else { submit() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true, onCompletion: attach)
    }
    /// The paperclip's files, into the discussion's own folder.
    private func attach(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard urls.count <= 20 else { throw YmuxError.message("Attach up to 20 files at a time") }
            let markdown = try urls.map { try model.importDiscussionFile(attachments, url: $0) }.joined(separator: "\n\n")
            if preview || !state.attachmentEditor.insertAttachment(markdown) {
                let text = state.text
                state.replace(text + (text.isEmpty ? "" : "\n\n") + markdown + "\n")
            }
            draftSave.cancel(); draft = state.text; error = nil
        } catch { self.error = error.localizedDescription }
    }
    /// Drag up to make the editor taller; double-click restores the default (as a goal's).
    private var resizeGrip: some View {
        Capsule().fill(Color.secondary.opacity(0.35)).frame(width: 36, height: 4)
            .frame(maxWidth: .infinity).frame(height: 8)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = resizeStart ?? editorHeight
                    resizeStart = start
                    editorHeight = min(max(start - value.translation.height, 60), 640)
                }
                .onEnded { _ in resizeStart = nil })
            .onTapGesture(count: 2) { editorHeight = NextComposer.defaultHeight }
            .help("Drag to resize the reply box · double-click to reset")
            .accessibilityLabel("Resize reply box")
            .padding(.top, -6)
    }
    /// A normal send clears its draft immediately and restores it on failure.
    /// Direct dictation sends standalone text and leaves the draft alone on success.
    private func submit(dictated: String? = nil) {
        let text = dictated ?? state.text
        if dictated == nil, state.isClearCommand {
            Task { @MainActor in
                do {
                    try await clear()
                    if state.text == text {
                        state.replace(""); draftSave.cancel(); draft = ""; preview = false
                    }
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
            return
        }
        let textBlocker = dictated == nil ? state.textBlocker : ComposerState.textBlocker(text)
        let blocker = dictated != nil && preview ? "the reply box is showing a Markdown preview"
            : textBlocker ?? sendBlocker
        if let blocker {
            if dictated != nil { retainDictation(text, reason: blocker) }
            else { error = "Not sent: " + blocker }
            return
        }
        if dictated == nil { state.replace(""); draftSave.cancel(); draft = ""; error = nil; preview = false }
        Task { @MainActor in
            do { try await send(text); if dictated != nil { error = nil } }
            catch {
                if dictated != nil { retainDictation(text, reason: error.localizedDescription) }
                else {
                    if state.isEmpty { state.replace(text); draftSave.cancel(); draft = text }
                    self.error = error.localizedDescription
                }
                // Opening a first chat replaces this composer before its request returns.
                if !showingEditor { model.ui.errorMessage = error.localizedDescription }
            }
        }
    }
    private func retainDictation(_ text: String, reason: String) {
        state.appendDictation(text)
        draftSave.cancel(); draft = state.text
        preview = false
        error = "Not sent: " + reason
        revealEditor()
    }
}

/// Saves a manager or quick chat reply box's draft shortly after a keystroke, not on
/// each one (#432). A defaults write is a synchronous message to cfprefsd, which took up
/// to seconds per key on a busy Mac, and it redrew every view that reads the draft.
/// The first keystroke sets the save off, so typing never postpones it for long.
@MainActor final class ComposerDraftSave {
    private var pending: (state: ComposerState, key: String)?
    private var task: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    func schedule(_ state: ComposerState, key: String) {
        pending = (state, key)
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
        guard task == nil else { return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.task = nil; self?.flush()
        }
    }
    /// Writes what's pending now.
    func flush() {
        task?.cancel(); task = nil
        guard let (state, key) = pending else { return }
        pending = nil
        if UserDefaults.standard.string(forKey: key) != state.text { UserDefaults.standard.set(state.text, forKey: key) }
    }
    /// Drops what's pending, before the draft is written directly.
    func cancel() { task?.cancel(); task = nil; pending = nil }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// The user's standing routing guidance (#157), on the goal manager page's Routing tab.
/// It reaches the goal manager when its conversation starts, so an edit applies once
/// it's cleared. A form field sized to its text, saved shortly after typing pauses.
private struct GoalRoutingEditor: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    @State private var text = ""
    @State private var loaded = false
    @State private var saved = true
    @State private var error: String?
    @FocusState private var focused: Bool
    var body: some View {
        let lineHeight = NSFont.systemFontSize * 1.35
        // Lines the text takes at about 90 characters a line, between 5 and 18.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + max(1, ($1.count + 89) / 90) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Routing instructions").font(.headline)
                Spacer()
                Text(error == nil ? (saved ? "Saved" : "Editing…") : "Not saved").font(.caption).foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(theme.dangerColor))
            }
            Text("How the goal manager should choose projects and models. It reads them when its conversation starts, so a change applies after you clear it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text).font(.body).scrollContentBackground(.hidden).focused($focused)
                    .accessibilityLabel("Routing instructions")
                if text.isEmpty {
                    Text("For example: Use the CVE project for CVE questions. Use xhigh effort for PR reviews.")
                        .foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                }
            }
            .frame(height: CGFloat(min(max(lines, 5), 18)) * lineHeight + 8)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? theme.focusColor.opacity(0.85) : theme.borderColor, lineWidth: focused ? 2 : 1))
            if let error { Text(error).font(.callout).foregroundStyle(theme.dangerColor) }
        }
        .frame(maxWidth: 860, alignment: .leading)
        .onAppear { if !loaded { text = workspaceView.state.settings.goalRoutingInstructions ?? ""; loaded = true } }
        // Coalesce typing into one save shortly after it pauses; leaving the page saves at once.
        .task(id: text) {
            guard loaded else { return }
            if text != (workspaceView.state.settings.goalRoutingInstructions ?? "") { saved = false }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            save()
        }
        .onDisappear { if loaded { save() } }
    }
    private func save() {
        do { try model.setGoalRoutingInstructions(text); error = nil; saved = true } catch { self.error = error.localizedDescription }
    }
}

/// A project's goals and standalone sessions; replaces the Projects sidebar mode.
struct NextProjectPage: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let projectID: String
    @Binding var destination: Destination?
    @State private var creating = false
    var body: some View {
        let project = workspaceView.projects.first { $0.id == projectID }
        let goals = workspaceView.goals(inProject: projectID)
        let sessions = workspaceView.state.sessions.filter { $0.projectID == projectID && $0.isStandalone && !$0.isSideChat && !$0.archived }
        let archived = workspaceView.isProjectArchived(projectID)
        List {
            if archived {
                Section {
                    Label("Archived. ymux leaves this project out of New goal, quick chat and the goal manager's project list. Giving a goal work here sets the status in PROJECT.md back to active.", systemImage: "archivebox")
                        .foregroundStyle(.secondary).accessibilityIdentifier("projectArchivedNote")
                }
            }
            Section {
                HStack(spacing: 12) {
                    Button("Open notes") { GoalActions.openInObsidian(model, projectPath: projectID) }
                    Button("New standalone session") {
                        creating = true
                        model.ui.perform {
                            defer { creating = false }
                            let id = try await model.createStandaloneSession(projectID: projectID)
                            model.ui.openConversation(id)
                        }
                    }.disabled(creating || !model.view.canStartNewWork)
                    Button(archived ? "Unarchive" : "Archive") { ProjectArchiveActions.set(model, projectID, archived: !archived) }
                        .help(archived ? "Offer this project in New goal and quick chat again" : "Leave this project out of New goal, quick chat and the goal manager's list. This sets status to archived in PROJECT.md.")
                        .disabled(project == nil && !archived)
                    Spacer()
                    if let project { Text(project.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).textSelection(.enabled) }
                }
            }
            Section("Goals") {
                if goals.isEmpty { Text("No goals yet").foregroundStyle(.secondary) }
                let summaries = goals.compactMap { model.projection.goals[$0.id] }
                ForEach(summaries.sorted { $0.phase < $1.phase }) { goal in
                    Button { destination = .goal(goal.id) } label: { NextGoalRow(goal: goal).contentShape(Rectangle()) }.buttonStyle(.plain)
                }
            }
            if !sessions.isEmpty {
                Section("Standalone sessions") {
                    ForEach(sessions) { session in
                        Button { model.ui.openConversation(session.id) } label: {
                            HStack { workspaceView.phase(of: session).mark; Text(session.title); Spacer(); ModelChip(session: session) }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        .onAppear { _ = model.ui.selectProject(projectID, includeArchived: false) }
    }
}

/// Quick chat's page (#303), laid out as the goal manager's (#280): the discussion of what you
/// asked and its answers, and a reply box whose chips choose the project and model. The
/// terminal stays in the agent panel; Clear is in the toolbar, and Hand Off and Clear
/// are in its ⋯ menu. The first message starts quick chat when there's none yet. Its past
/// conversations are the second tab (#479).
struct NextQuickChatPage: View {
    let conversationID: String?
    let detailWidth: CGFloat
    let action: (WorkspaceAction) -> Void
    @LiveModel var model: any WorkspaceHost
    @Binding var tab: ConversationTab
    let past: PastSessionsBrowser
    let clear: () async throws -> Void
    let restored: () -> Void
    private var workspaceView: WorkspaceView { model.view }
    @State private var shown = 30
    @State private var discussionFocus: String?
    @State private var older: [GoalLedgerEntry] = []
    @State private var olderClears = 0
    @State private var filesRevision = 0
    var body: some View {
        let chat = workspaceView.quickChat(conversationID)
        let record = chat.flatMap { workspaceView.discussionForQuickChat($0.id) }
        let recent = record?.entries ?? []
        let clears = record?.clears ?? 0
        let entries = olderClears == clears && !older.isEmpty ? older + recent : recent
        let project = chat.flatMap { session in workspaceView.projects.first { $0.id == session.projectID } } ?? workspaceView.quickChatProject
        let draftKey = quickChatDraftKey(chat?.id, host: (model as? RemoteHost)?.config.id)
        VStack(spacing: 0) {
            if tab == .pastSessions {
                NextPastSessions(model: model, browser: past, restored: restored, managerID: chat?.id)
            } else {
                SessionDiscussion(model: model, label: "Quick chat", threadID: NextThreadHTML.quickChatThreadID, entries: entries,
                                  identity: "quick-chat-\(chat?.id ?? "none")-\(clears)-\(filesRevision)",
                                  brief: Self.brief(project: project?.name), showsModel: false,
                                  attachments: .quickChat, shown: $shown, focus: $discussionFocus,
                                  apps: InlineAppPage.session(model, surface: .quickChat, entries: entries, draftKey: draftKey, send: { _ = try await model.messageQuickChat($0, conversationID: conversationID) }))
                Divider()
            }
            let chatApprovals = chat.map { c in workspaceView.attention.filter { $0.sessionID == c.id && $0.card != nil } } ?? []
            if !chatApprovals.isEmpty {
                VStack(spacing: 8) {
                    ForEach(chatApprovals) { req in
                        AttentionView(model: model, request: req)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Divider()
            }
            DiscussionComposer(model: model, label: "Ask quick chat", draftKey: draftKey, attachments: .quickChat,
                               working: chat?.activeTurn != nil,
                               sendBlocker: model.quickChatSendBlocker(conversationID: conversationID),
                               clear: clear, send: { text in
                                   // The first message starts quick chat, selecting it as the page does.
                                   let id: String
                                   if let conversationID { id = conversationID }
                                   else { id = try await model.ui.openQuickChat() }
                                   try await model.messageQuickChat(text, conversationID: id)
                               }, editorVisible: tab != .pastSessions, revealEditor: { tab = .discussion }) {
                // Reserve room for the editor padding, preview, attachments and Send.
                QuickChatOptions(chat: chat, project: project, maxChipWidth: max(200, detailWidth - 180), action: action, model: model)
            }
        }
        .onChange(of: record?.clears ?? 0) { _, _ in shown = 30; discussionFocus = nil }
        .onChange(of: chat?.id) { _, _ in shown = 30; discussionFocus = nil }
        .task(id: recent.first?.id) {
            guard let host = model as? RemoteHost, let id = chat?.id else { return }
            older = []
            guard let cursor = recent.first?.id, recent.count == HostAPI.recentEntryLimit else { return }
            do {
                let previous = try await host.earlierQuickChatEntries(id, before: cursor, clears: clears)
                guard !Task.isCancelled else { return }
                olderClears = clears
                older = previous
            } catch { if !Task.isCancelled { host.ui.errorMessage = error.localizedDescription } }
        }
        .task(id: entries.map(\.id)) {
            guard let host = model as? RemoteHost, let id = chat?.id else { return }
            if await host.mirrorQuickChatFiles(id, entries: entries) { filesRevision += 1 }
        }
        // Looking at the page reads quick chat's answers, as opening a goal does.
        .onAppear { if tab != .pastSessions { model.markQuickChatDiscussionSeen(conversationID: conversationID) } }
        .onChange(of: tab) { _, tab in if tab != .pastSessions { model.markQuickChatDiscussionSeen(conversationID: conversationID) } }
        .onChange(of: record?.unseenAt != nil) { _, unseen in if unseen, tab != .pastSessions { model.markQuickChatDiscussionSeen(conversationID: conversationID) } }
    }
    /// The thread's opening card.
    static func brief(project: String?) -> String {
        let place = project.map { "Runs in **\(LedgerMarkdown.escape($0))**." } ?? "Choose a project for it below."
        return "For quick questions that don't belong to a goal. \(place) Ask it to hand the discussion to the goal manager when it should become a goal. **Clear conversation** in the toolbar starts over and keeps this one in Past Sessions."
    }
}

/// Both session conversations, and their past ones, keep a small rendered window into their saved history.
struct SessionDiscussion: View {
    let model: any WorkspaceHost
    let label: String
    let threadID: String
    let entries: [GoalLedgerEntry]
    let identity: String
    let brief: String
    let showsModel: Bool
    let attachments: SessionDiscussionKind
    @Binding var shown: Int
    @Binding var focus: String?
    var opening: LedgerFind? = nil
    let apps: InlineAppPage?

    var body: some View {
        DiscussionFindPane(identity: identity, entries: entries, focus: $focus, opening: opening) { find, moveFind in
            let discussion = GoalDiscussion(entries: entries, openActions: [], focus: focus, recentCount: shown, keepsOpeningEntry: false)
            let thread = NextThreadHTML.sessionThread(model, label: label, threadID: threadID, discussion: discussion, brief: brief, showsModel: showsModel)
            LedgerWebView(html: thread.html, patchable: (thread.head, thread.blocks), assetDirectory: model.discussionAttachmentDirectory(attachments),
                          identity: identity, entryCount: discussion.entryCount, opensAtBottom: true, revealNewEntry: discussion.lastAuthorID == "human",
                          find: find, onFindEdge: moveFind, mentionHost: model, apps: apps,
                          onAction: { operation, _, _ in if operation == "expand" { shown += 20 } })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One menu item per remote conversation, including an entry point for a
/// host without a chat. The Mac's other conversations have sidebar rows.
struct QuickChatHostChoice: Identifiable {
    let id: Destination
    let title: String
    let symbol: String

    @MainActor static func choices(_ hosts: [RemoteHost]) -> [Self] {
        var choices = [Self(id: .quickChat, title: "This Mac", symbol: "desktopcomputer")]
        for host in hosts {
            let view = host.view
            let chats = view.quickChats
            guard host.hello?.supports(.quickChat) == true || !chats.isEmpty else { continue }
            let name = host.config.name + (host.isConnected ? "" : " (offline)")
            let symbol = host.isConnected ? "icloud" : "icloud.slash"
            if chats.isEmpty {
                choices.append(Self(id: .chat(host.config.id, nil), title: name, symbol: symbol))
            }
            for (index, chat) in chats.enumerated() {
                var title = name
                if chats.count > 1 { title += " · \(index + 1). " + String(view.quickChatDescription(chat.id).prefix(60)) }
                if view.isHeldUp(chat.id) { title += " · Needs you" }
                else if view.discussionForQuickChat(chat.id)?.unseenAt != nil { title += " · Unread" }
                else if chat.activeTurn != nil || view.hasBackgroundWork(chat) { title += " · Working" }
                choices.append(Self(id: .chat(host.config.id, chat.id), title: title, symbol: symbol))
            }
        }
        return choices
    }
}

private struct QuickChatHostPicker: View {
    @ObservedObject private var remotes = RemoteHosts.shared
    let remote: RemoteHost?
    let chatID: String?
    let action: (WorkspaceAction) -> Void

    var body: some View {
        let choices = QuickChatHostChoice.choices(remotes.hosts)
        if choices.count > 1 {
            let selected: Destination = remote.map { .chat($0.config.id, chatID) } ?? .quickChat
            let name = remote?.config.name ?? "This Mac"
            Menu {
                Picker("Host", selection: Binding(get: { selected }, set: { action(.switchQuickChat(host: $0.chatHost, id: $0.chatID)) })) {
                    ForEach(choices) { choice in
                        Label(choice.title, systemImage: choice.symbol).tag(choice.id)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                Label("On " + name, systemImage: remote.map { $0.isConnected ? "icloud" : "icloud.slash" } ?? "desktopcomputer")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary)
            .help("Switch quick chat host or conversation")
        }
    }
}

/// Quick chat's host, project and model, as chips under its reply box in the style of New goal's
/// (#303). A new project starts a new quick chat there, so it asks first when the current one
/// has a discussion; a new model applies to this conversation from its next answer, and to
/// later quick chats.
private struct QuickChatOptions: View {
    let chat: Session?
    let project: Project?
    let maxChipWidth: CGFloat
    let action: (WorkspaceAction) -> Void
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @State private var choosingProject = false
    @State private var pendingProject: String?
    var body: some View {
        let current = chat?.modelChoice ?? workspaceView.state.settings.quickChatModel ?? workspaceView.defaultModelChoice
        let available = workspaceView.availableModelChoices
        // Leave room for Send in the 380 pt detail pane. Wrap whole chips
        // before truncating a host, project or model name.
        FeedFlowLayout(spacing: 10) {
            QuickChatHostPicker(remote: model as? RemoteHost, chatID: chat?.id, action: action)
                .frame(maxWidth: maxChipWidth)
            Button { choosingProject = true } label: { chip(project?.name ?? "Choose a project…") { Image(systemName: "folder") } }
                .buttonStyle(.plain).frame(maxWidth: maxChipWidth)
                .help("Quick chat's project; type to filter. A new project starts a new quick chat.")
                .accessibilityLabel("Quick chat project").accessibilityValue(project?.name ?? "None")
                .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
                    ProjectPicker(targets: workspaceView.projectTargets(), archivedTargets: workspaceView.projectTargets(archived: true), current: project?.id ?? "", choose: { id in
                        choosingProject = false
                        guard id != project?.id else { return }
                        if chat.map(workspaceView.quickChatIsEmpty) ?? true { switchProject(id) } else { pendingProject = id }
                    })
                }
            Menu {
                if chat?.activeTurn != nil { Text("Quick chat is answering: a new model stops the answer and continues it.") }
                ForEach(AgentProvider.allCases) { provider in
                    let choices = available.filter { $0.provider == provider }
                    if !choices.isEmpty {
                        Section(provider.title) {
                            ForEach(choices) { choice in
                                Button { choose(choice) } label: {
                                    if choice == current { Label(choice.shortLabel, systemImage: "checkmark") } else { Text(choice.shortLabel) }
                                }
                            }
                        }
                    }
                }
            } label: {
                chip(current?.shortLabel ?? "Default model") {
                    if let current { HarnessGlyph(provider: current.provider).frame(width: 14, height: 14) }
                    else { Image(systemName: "cpu") }
                }
            }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).frame(maxWidth: maxChipWidth)
                .help("Quick chat's model. It applies from the next answer and is kept for later quick chats.")
                .accessibilityLabel("Quick chat model").accessibilityValue(current?.label ?? "Default")
        }
        .alert("Start a new quick chat?", isPresented: Binding(get: { pendingProject != nil }, set: { if !$0 { pendingProject = nil } })) {
            Button("Start New Chat") { if let id = pendingProject { switchProject(id) }; pendingProject = nil }
            Button("Cancel", role: .cancel) { pendingProject = nil }
        } message: {
            let name = pendingProject.flatMap { id in workspaceView.projects.first { $0.id == id }?.name } ?? "that project"
            Text("Quick chat runs in one project, so it starts a new conversation in \(name). This conversation stays open.")
        }
    }
    private func chip(_ text: String, @ViewBuilder icon: () -> some View) -> some View {
        Label { Text(text) } icon: { icon() }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
    }
    private func switchProject(_ id: String) {
        action(.newQuickChat(host: (model as? RemoteHost)?.config.id, project: id))
    }
    private func choose(_ choice: ModelChoice) {
        model.ui.perform { try await model.setQuickChatModel(choice, conversationID: chat?.id) }
    }
}

/// Quick chat's ⋯ menu: its terminal, Stop, Hand off, and Clear, which says why it can't run now.
struct QuickChatMenu: View {
    @LiveModel var model: any WorkspaceHost
    let chat: Session?
    let clearBlocker: String?
    let clear: () -> Void
    let action: (WorkspaceAction) -> Void
    var body: some View {
        let host = (model as? RemoteHost)?.config.id
        let newChat = WorkspaceAction.newQuickChat(on: model, chat: chat)
        Button("New Conversation") { if let newChat { action(newChat) } }.disabled(newChat == nil)
        if let chat {
            Button("Rename…") { action(.renameQuickChat(host: host, id: chat.id)) }
            if model.view.quickChats.count > 1 {
                Button("Close Conversation") { model.ui.perform { try await model.closeQuickChatConversation(chat.id) } }
            }
            Divider()
            Button("Show Terminal") { model.ui.openConversation(chat.id) }
            if chat.activeTurn != nil {
                Button("Stop") { model.ui.perform { try await model.interrupt(chat.id) } }
            }
            Divider()
            let handOff = handOffBlocker(chat)
            Button("Hand Off to Goal Manager") {
                model.ui.perform { try await model.messageQuickChat("Hand off this discussion to the goal manager so it can create a goal from it.", conversationID: chat.id) }
            }.disabled(handOff != nil)
            if let handOff { Text(handOff) }
            Divider()
        }
        Button("Clear Quick Chat", action: clear).disabled(clearBlocker != nil)
        if let clearBlocker { Text(clearBlocker) }
    }
    private func handOffBlocker(_ chat: Session) -> String? {
        if model.view.topManager == nil { return "Set up the goal manager to hand off discussions." }
        if chat.activeTurn != nil || chat.activity != "Idle" || !model.view.canStartWork(provider: chat.provider) { return "Wait for quick chat to finish." }
        return nil
    }
}
