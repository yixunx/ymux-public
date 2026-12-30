import SwiftUI
import YmuxProtocol

/// The Manager tab (#280): the Mac's goal manager page on the phone, laid out as a goal is
/// (`GoalView`). Its discussion, a reply box that messages the goal manager (or steers it
/// while it works). The toolbar clears the oldest conversation or closes any other one.
/// The Mac keeps discussions with messages in Past Sessions (#479).
struct ManagerView: View {
    let model: AppModel
    @State private var draft = ""
    @State private var drafts: [String: String] = [:]
    @State private var photos: [String: [PendingImage]] = [:]
    @State private var changingConversation = false
    @State private var pageWidth: CGFloat = 390
    private var multiple: Bool { model.managers.count > 1 }
    private var title: String { multiple ? manager?.description ?? "Goal manager" : "Goal manager" }
    /// Photos for the goal manager (#325), when the Mac lists `manager.attachments`.
    @State private var images: [PendingImage] = []
    @State private var imageError: String?
    @State private var clearError: String?
    @State private var clearAttempt: (requestID: String, draft: String)?
    @State private var shown = DiscussionWindow.page
    @State private var loadingOlder = false
    @State private var editing: HostClient.Command?
    @State private var path: [String] = []
    @FocusState private var composing: Bool

    private var manager: HostAPI.ManagerState? { model.manager }
    private var thread: HostClient.ManagerThread? { model.managerThread.flatMap { $0.sessionID == model.manager?.sessionID ? $0 : nil } }
    private var queued: [HostClient.Command] { model.queue.filter(model.showsManagerCommand) }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header
                        if let thread {
                            if thread.entries.count > shown || thread.before != nil {
                                Button { Task { await showOlder() } } label: {
                                    if loadingOlder { ProgressView() } else { Text("Show earlier posts") }
                                }
                                .buttonStyle(.borderless).frame(maxWidth: .infinity).accessibilityIdentifier("showOlder")
                            }
                            DiscussionEntries(entries: thread.entries.prefix(shown).reversed()) { ManagerEntryView(entry: $0, model: model) }
                            if thread.entries.isEmpty && queued.isEmpty {
                                Text("No messages yet. What you send here, and the goal manager's answers, show here and on your Mac.")
                                    .foregroundStyle(.secondary).accessibilityIdentifier("managerEmpty")
                            }
                        }
                        ForEach(model.refusedManagerCommands, id: \.0.refusedID) { command, message in
                            RefusedView(command: command, message: message) { model.dismissRefused(command.requestID) }
                        }
                        ForEach(queued, id: \.queuedID) { command in
                            QueuedView(command: command, sending: model.inFlight == command.requestID,
                                       edit: { editing = command }, delete: { Task { await model.remove(command.requestID) } })
                        }
                        ForEach(manager?.pendingRequests ?? []) { request in
                            PhoneApprovalCard(model: model, approval: request)
                        }
                        if manager?.running == true {
                            WorkingLine(text: "Working…").accessibilityIdentifier("managerWorking")
                        }
                        if model.showsDiagnostics { Text(model.diagnostics).font(.caption2).accessibilityIdentifier("diagnostics") }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    // Your posts' bands run past this margin to the screen's edges (#297).
                    .padding(EntrySeparation.pageMargin)
                }
                .defaultScrollAnchor(.bottom)
                // A swipe down puts the keyboard away, as in Messages (#283): it covers the tab bar.
                .scrollDismissesKeyboard(.interactively)
                .modifier(DiscussionScrolling(proxy: proxy, hasOlder: (thread?.entries.count ?? 0) > shown || thread?.before != nil,
                                              key: [shown, thread?.entries.count ?? 0]) { await showOlder() })
                .onChange(of: manager?.pendingRequests?.map(\.id)) { proxy.scrollTo("bottom") }
                .onChange(of: model.managerRequest) {
                    path = []
                    composing = false
                    proxy.scrollTo("bottom")
                }
                .onChange(of: queued.count) { proxy.scrollTo("bottom") }
                .onChange(of: thread?.entries.first?.id) { proxy.scrollTo("bottom") }
                .onChange(of: manager?.running) { proxy.scrollTo("bottom") }
            }
            .safeAreaInset(edge: .bottom) { if manager != nil { composer } }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { GoalView(model: model, goalID: $0).toolbar(.hidden, for: .tabBar) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { ConnectionButton(model: model) }
                if let manager {
                    if multiple {
                        ToolbarItem(placement: .principal) { conversationMenu(manager) }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if model.supports(.managerConversations) {
                            Button { change(.new) } label: { Label("New Conversation", systemImage: "plus") }
                                .accessibilityIdentifier("managerNew").disabled(!canChange)
                        }
                        if multiple, manager.sessionID != model.managers.first?.sessionID {
                            Button("Close conversation", systemImage: "xmark.circle") { change(.close(manager.sessionID)) }
                                .labelStyle(.iconOnly)
                                .accessibilityIdentifier("managerCloseToolbar")
                                .disabled(!canChange)
                        } else {
                            Button(action: clearConversation) { Label("Clear conversation", systemImage: "eraser") }
                                .labelStyle(.iconOnly)
                                .accessibilityIdentifier("managerClear")
                                .disabled(clearBlocker != nil)
                        }
                        Menu {
                            Button("Clear Goal Manager", action: clearConversation)
                                .disabled(clearBlocker != nil)
                            if let clearBlocker { Text(clearBlocker) }
                        } label: { Label("Goal manager actions", systemImage: BarSymbol.more) }
                            .accessibilityIdentifier("managerMenu")
                    }
                }
            }
            .task(id: model.connection == .connected) { await model.loadManager() }
            .onChange(of: manager?.sessionID) { old, new in
                if let old, model.managers.contains(where: { $0.sessionID == old }) {
                    drafts[old] = draft
                    photos[old] = images
                }
                draft = new.flatMap { drafts.removeValue(forKey: $0) } ?? ""
                images = new.flatMap { photos.removeValue(forKey: $0) } ?? []
                clearError = nil
                clearAttempt = nil
                imageError = nil
                shown = DiscussionWindow.page
            }
            .onChange(of: manager?.clears) { shown = DiscussionWindow.page }
            .onChange(of: clearOutcome, initial: true) { _, outcome in
                guard let outcome, let attempt = clearAttempt else { return }
                clearAttempt = nil
                switch outcome {
                case .done:
                    clearError = nil
                    if draft == attempt.draft, images.isEmpty { draft = ""; composing = false }
                case .failed(let failure):
                    clearError = failure.message
                    model.dismissRefused(attempt.requestID)
                }
            }
            // An inline app's Put in Reply Box (#356).
            .onChange(of: model.composerInsert?.id) { _, _ in
                guard let insert = model.composerInsert, insert.target == AttachmentImages.manager else { return }
                draft += (draft.isEmpty ? "" : "\n\n") + insert.text
                model.composerInsert = nil
            }
            .refreshable { await model.refresh() }
            .sheet(item: Binding(get: { editing.map(Identified.init) }, set: { editing = $0?.value })) { item in
                ReplySheet(title: "Edit message", quoted: nil, initial: item.value.text ?? "") { text, _ in
                    Task { await model.edit(item.value.with(text: text)) }
                }
            }
        }
        .opensGoals(model) { if path.last != $0 { path.append($0) } }
    }

    private var canChange: Bool { model.connection == .connected && !changingConversation }

    private func change(_ action: AppModel.ConversationAction) {
        guard canChange else { return }
        changingConversation = true
        Task {
            defer { changingConversation = false }
            do {
                try await model.changeConversation(action)
                if case .new = action { composing = true }
            } catch { clearError = error.localizedDescription }
        }
    }

    private func conversationMenu(_ current: HostAPI.ManagerState) -> some View {
        Menu {
            ForEach(model.managers, id: \.sessionID) { item in
                Button { change(.open(item.sessionID)) } label: {
                    let name = item.description ?? item.title
                    if item.sessionID == current.sessionID { Label(name, systemImage: "checkmark") }
                    else if item.running { Label(name, systemImage: "progress.indicator") }
                    else { Text(name) }
                    if item.running { Text("Working") }
                }
            }
            Divider()
            Button { change(.new) } label: { Label("New Conversation", systemImage: "plus") }
            Button("Close This Conversation", role: .destructive) { change(.close(current.sessionID)) }
                .accessibilityIdentifier("managerClose")
        } label: {
            HStack(spacing: 4) {
                Text(title).font(.headline).lineLimit(1)
                Image(systemName: "chevron.down.circle.fill").font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            // UIKit centres a principal item's intrinsic size behind adjacent toolbar
            // controls. Reserve those controls and truncate only the description.
            .frame(maxWidth: max(74, min(300, pageWidth - 266))).foregroundStyle(.primary)
        }.disabled(!canChange).accessibilityLabel(title).accessibilityIdentifier("managerSwitch")
    }

    private var clearBlocker: String? { model.managerClearBlocker }
    private var clearOutcome: HostClient.Outcome? { clearAttempt.flatMap { model.outcomes[$0.requestID] } }

    private func clearConversation() {
        do { try model.clearManager() }
        catch { clearError = error.localizedDescription }
    }

    @ViewBuilder private var header: some View {
        if let manager {
            VStack(alignment: .leading, spacing: 6) {
                Text("Goal manager").font(.title2.bold())
                HStack(spacing: 6) {
                    PhaseDot(phase: manager.running ? "working" : manager.phase, running: manager.running)
                    Text(manager.phaseTitle)
                    if let model = manager.model { Text("·"); Text(model) }
                }.font(.subheadline).foregroundStyle(.secondary)
                Text("Routes your requests across projects: it creates goals and sets up their lead agents.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
        } else if !model.supports(.managerDiscussion) || model.managerThread == nil {
            Text(model.connection == .connected ? "Loading the goal manager…" : "The goal manager loads once ymux on your Mac is reachable.")
                .foregroundStyle(.secondary)
        } else {
            ContentUnavailableView("No goal manager", systemImage: "sparkles", description: Text("Set one up in ymux on your Mac. It routes your requests across projects and sets up goals."))
        }
    }

    private func showOlder() async {
        guard let thread, !loadingOlder else { return }
        switch DiscussionWindow.step(shown: shown, cached: thread.entries.count, hasOlder: thread.before != nil) {
        case .none: break
        case .grow(let count): shown = count
        case .load:
            loadingOlder = true; defer { loadingOlder = false }
            await model.loadOlderManagerEntries()
            if let now = model.managerThread?.entries.count, now > shown { shown = min(now, shown + DiscussionWindow.page) }
        }
    }

    /// As a goal's reply box: photos from the library or the clipboard go with the message, when
    /// the Mac can take them (an older one would post only the text).
    private var composer: some View {
        let attaches = model.supports(.managerAttachments)
        return VStack(alignment: .leading, spacing: 6) {
            if attaches { AttachmentStrip(images: $images, error: $imageError, composing: composing) }
            if let clearError {
                Text(clearError).font(.caption).foregroundStyle(.red).accessibilityIdentifier("managerClearError")
            }
            HStack(alignment: .bottom, spacing: 8) {
                if attaches { AttachPhotoButton(images: $images, error: $imageError).padding(.bottom, 4) }
                let placeholder = multiple ? "Message “" + title + "”…" : manager?.running == true ? "Steer the goal manager" : "Message the goal manager"
                TextField(placeholder, text: $draft, axis: .vertical)
                    .lineLimit(1...8).textFieldStyle(.roundedBorder).focused($composing)
                    .accessibilityIdentifier("managerComposer")
                Button {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), sending = attaches ? images.map(\.png) : []
                    guard !text.isEmpty || !sending.isEmpty else { return }
                    clearError = nil
                    if ClearConversationCommand.matches(text, hasAttachments: !images.isEmpty) {
                        do { clearAttempt = (try model.clearManager(), draft) }
                        catch { clearError = error.localizedDescription }
                        return
                    }
                    draft = ""; images = []; imageError = nil
                    // Sent: the keyboard goes, so the answer and the tab bar are in view (#283).
                    composing = false
                    let id = model.managerConversationID
                    Task { await model.messageManager(text, images: sending, conversationID: id) }
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title) }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (images.isEmpty || !attaches))
                .accessibilityLabel("Send").accessibilityIdentifier("managerSend")
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }
}

/// A goal manager post: as a goal's (`EntryView`), by "Goal manager" as the Mac names it, and an
/// answer to a turn ymux started is quieter, under a line saying what started it.
struct ManagerEntryView: View {
    let entry: HostAPI.Entry
    /// For its images (#325), read with `manager.attachment`.
    var model: AppModel? = nil
    var body: some View {
        if entry.kind == "update" {
            EntryView(entry: entry, model: model, goalID: AttachmentImages.manager, agentName: "Goal manager", quiet: true).accessibilityIdentifier("managerUpdate")
        } else {
            EntryView(entry: entry, model: model, goalID: AttachmentImages.manager, agentName: "Goal manager")
        }
    }
}
