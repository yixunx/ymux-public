import SwiftUI
import YmuxProtocol

struct GoalView: View {
    let model: AppModel
    let goalID: String
    @State private var draft = ""
    /// The request the reply answers; nil replies to the discussion (ReplyTarget).
    @State private var target: String?
    /// The newest posts laid out (DiscussionWindow).
    @State private var shown = DiscussionWindow.page
    @State private var loadingOlder = false
    @State private var completing: String?
    @State private var editing: HostClient.Command?
    @State private var images: [PendingImage] = []
    @State private var imageError: String?
    @State private var discussionChoiceReplies: [String: String] = [:]
    /// The Agents list, opened from the More menu (#397).
    @State private var showingAgents = false
    @FocusState private var composing: Bool

    private var goal: HostAPI.GoalSummary? { model.goals.first { $0.id == goalID } ?? model.details[goalID]?.summary }
    private var discussion: HostClient.Discussion? { model.discussions[goalID] }
    private var queued: [HostClient.Command] { model.queue.filter { $0.goalID == goalID && !$0.isMarkSeen } }
    private var requests: [String] { goal.map { $0.status == "done" ? [] : $0.humanActions } ?? [] }
    private var replyTarget: String? { ReplyTarget.valid(target, requests: requests) }
    private var working: Bool { goal.map(GoalStatus.agentWorking) ?? false }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy (DiscussionWindow): a lazy stack estimated the heights of posts it hadn't
                // drawn, so a long cached discussion opened at the bottom on blank space.
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if let discussion {
                        if discussion.entries.count > shown || discussion.before != nil {
                            Button { Task { await showOlder() } } label: {
                                if loadingOlder { ProgressView() } else { Text("Show earlier posts") }
                            }
                            .buttonStyle(.borderless).frame(maxWidth: .infinity).accessibilityIdentifier("showOlder")
                        }
                        // Each list has its own IDs: a delivered reply's entry takes its request ID, and a
                        // stack that saw the same ID under "queued" would keep showing the old view.
                        posts(discussion)
                    } else {
                        Text(model.connection == .connected ? "Loading the discussion…" : "The discussion loads once ymux on your Mac is reachable.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.refused(goalID), id: \.0.refusedID) { command, message in
                        RefusedView(command: command, message: message) { model.dismissRefused(command.requestID) }
                    }
                    ForEach(queued, id: \.queuedID) { command in
                        QueuedView(command: command, sending: model.inFlight == command.requestID,
                                   edit: { editing = command }, delete: { Task { await model.remove(command.requestID) } })
                    }
                    // As the Manager tab's (#302), while its dot has the green ring: the lead, a
                    // worker or a subgoal's agent is at work.
                    if working { WorkingLine(text: GoalStatus.working + "…").accessibilityIdentifier("goalWorking") }
                    if model.showsDiagnostics { Text(model.diagnostics).font(.caption2).accessibilityIdentifier("diagnostics") }
                    Color.clear.frame(height: 1).id("bottom")
                }
                // Your posts' bands run past this margin to the screen's edges (#297).
                .padding(EntrySeparation.pageMargin)
            }
            .defaultScrollAnchor(.bottom)
            // A swipe down puts the keyboard away, as in Messages (#283); a plain ScrollView never does.
            .scrollDismissesKeyboard(.interactively)
            .modifier(DiscussionScrolling(proxy: proxy, hasOlder: (discussion?.entries.count ?? 0) > shown || discussion?.before != nil,
                                          key: [shown, discussion?.entries.count ?? 0]) { await showOlder() })
            .onChange(of: queued.count) { proxy.scrollTo("bottom") }
            .onChange(of: discussion?.entries.first?.id) { _, id in
                if let id, let asked = discussionChoiceReplies.removeValue(forKey: id),
                   let index = discussion?.entries.firstIndex(where: { $0.id == asked }) {
                    shown = max(shown, index + 1)
                }
                proxy.scrollTo("bottom")
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(goal?.title ?? "Goal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { GoalBackgroundMenu(model: model, goalID: goalID) { showingAgents = true } }
            // iOS 26 puts neighbouring items in one glass capsule; More's symbol and Mark as Done's
            // words then looked like one button with a gap in the middle (#288). The HIG says to keep
            // text-labelled actions apart with fixed space.
            if GoalBackgroundMenu.shown(model, goalID), #available(iOS 26, *) {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            ToolbarItem(placement: .topBarTrailing) { GoalStatusButton(model: model, goalID: goalID) }
        }
        .navigationDestination(isPresented: $showingAgents) { AgentsView(model: model, goalID: goalID) }
        .task(id: model.connection == .connected) { await model.open(goalID) }
        .refreshable { await model.refresh() }
        .sheet(item: Binding(get: { editing.map(Identified.init) }, set: { editing = $0?.value })) { item in
            ReplySheet(title: "Edit reply", quoted: item.value.quotedAction, initial: item.value.text ?? "") { text, _ in
                Task { await model.edit(item.value.with(text: text)) }
            }
        }
        .confirmationDialog("Mark this action done?", isPresented: Binding(get: { completing != nil }, set: { if !$0 { completing = nil } }), titleVisibility: .visible) {
            Button("Done") { if let action = completing { Task { await model.complete(goalID, action: action) } }; completing = nil }
        } message: { Text(completing ?? "") }
    }

    private func posts(_ discussion: HostClient.Discussion) -> some View {
        let history = discussion.entries.reversed().reduce(into: ActionChoiceHistory()) { history, entry in
            let isReply = entry.authorID == "human" && entry.kind == "reply" && entry.deletedAt == nil
            history.record(entryID: entry.id, actions: entry.actions, replyTo: isReply ? entry.quotedAction : nil, body: entry.markdown)
        }
        return DiscussionEntries(entries: discussion.entries.prefix(shown).reversed()) { entry in
            EntryView(entry: entry, model: model, goalID: goalID, leadID: goal?.lead?.sessionID,
                      openChoices: openChoices(for: entry, history: history), actionReplies: history.replies[entry.id] ?? [:],
                      onChoiceSend: { discussionChoiceReplies[$0] = entry.id })
        }
    }

    private func openChoices(for entry: HostAPI.Entry, history: ActionChoiceHistory) -> [String: ActionChoices] {
        guard let goal, entry.deletedAt == nil else { return [:] }
        return entry.actions.reduce(into: [:]) { choices, action in
            if history.lastAsked[action] == entry.id { choices[action] = model.choices(goal, action) }
        }
    }

    @ViewBuilder private var header: some View {
        if let goal {
            VStack(alignment: .leading, spacing: 6) {
                Text(goal.title).font(.title2.bold())
                HStack(alignment: .top, spacing: 8) {
                    PhaseDot(phase: goal.phase, running: GoalStatus.agentWorking(goal)).padding(.top, 5)
                    // One text, so a long status ("Needs you · Agent working", #293) wraps as a line, not per part.
                    Text(([GoalStatus.title(goal)] + [goal.lead.map { "\($0.title): \($0.phaseTitle)" }, goal.projectName].compactMap { $0 }).joined(separator: " · "))
                }.font(.subheadline).foregroundStyle(.secondary)
                // Once, when the background problem below says the same (#295).
                if let note = goal.attentionNote, goal.attentionNoteInProblem != true { Text(note).font(.callout).foregroundStyle(.orange) }
                // Why a background goal left Background (#295); it goes back once that's resolved.
                // #396: the goal's lead and workers, each of which can be sent a prompt.
                if let agents = goal.agents, !agents.isEmpty, model.supports(.sessionPrompt) {
                    AgentsRow(model: model, goalID: goalID, agents: agents).padding(.top, 4)
                }
                if let problem = goal.backgroundProblem, goal.status != "done" {
                    Label { Text("Out of Background: " + problem) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .font(.callout).foregroundStyle(.orange).accessibilityIdentifier("backgroundProblem")
                }
            }
            let approvals = goal.pendingApprovals ?? []
            if !goal.humanActions.isEmpty || !approvals.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Needs you").font(.headline)
                    ForEach(approvals) { approval in
                        PhoneApprovalCard(model: model, approval: approval)
                    }
                    ForEach(goal.humanActions, id: \.self) { action in
                        VStack(alignment: .leading, spacing: 8) {
                            MentionText(action)
                            if let choices = model.choices(goal, action) { ChoiceButtons(model: model, goalID: goalID, action: action, choices: choices) }
                            HStack {
                                // Like the Mac: the reply box below answers this request, keeping what's typed.
                                Button("Reply") { target = action; composing = true }.buttonStyle(.bordered)
                                Button("Done") { completing = action }.buttonStyle(.bordered)
                            }
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            Divider()
        }
    }

    /// Lays out older posts when the top of the page is reached (DiscussionWindow).
    private func showOlder() async {
        guard let discussion, !loadingOlder else { return }
        switch DiscussionWindow.step(shown: shown, cached: discussion.entries.count, hasOlder: discussion.before != nil) {
        case .none: break
        case .grow(let count): shown = count
        case .load:
            loadingOlder = true; defer { loadingOlder = false }
            await model.loadOlder(goalID)
            if let now = self.discussion?.entries.count, now > shown { shown = min(now, shown + DiscussionWindow.page) }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Stays above the keyboard while typing, so the request the reply answers is always in view.
            if !requests.isEmpty { ReplyTargetMenu(requests: requests, target: replyTarget) { target = $0; composing = true } }
            if model.supports(.attachments) { AttachmentStrip(images: $images, error: $imageError, composing: composing) }
            HStack(alignment: .bottom, spacing: 8) {
                if model.supports(.attachments) { AttachPhotoButton(images: $images, error: $imageError).padding(.bottom, 4) }
                TextField(replyTarget == nil ? "Reply to the lead" : "Reply to this request", text: $draft, axis: .vertical)
                    .lineLimit(1...8).textFieldStyle(.roundedBorder).focused($composing)
                    .accessibilityIdentifier("composer")
                Button {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), sending = images.map(\.png)
                    guard !text.isEmpty || !sending.isEmpty else { return }
                    // The images go with whichever target the "Replying to" line shows.
                    let action = replyTarget
                    draft = ""; target = nil; images = []; imageError = nil
                    // Sent: the keyboard goes, so the answer and the page are in view (#283).
                    composing = false
                    Task {
                        if let action { await model.reply(goalID, action: action, text, images: sending) } else { await model.reply(goalID, text, images: sending) }
                    }
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title) }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty)
                .accessibilityLabel("Send").accessibilityIdentifier("send")
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
        // As on the Mac (#228): an empty reply box answers the goal's first open request.
        // An inline app's Put in Reply Box (#356).
        .onChange(of: model.composerInsert?.id) { _, _ in
            guard let insert = model.composerInsert, insert.target == goalID else { return }
            draft += (draft.isEmpty ? "" : "\n\n") + insert.text
            model.composerInsert = nil
        }
        .onChange(of: composing) { _, now in
            if now, draft.isEmpty { target = ReplyTarget.opening(current: replyTarget, requests: requests) }
        }
    }
}

/// The composer's "Replying to" line. Tapping it lists the goal's open requests in full,
/// and the discussion. A sheet rather than a menu: above the keyboard a menu had room
/// for about one long request and had to be scrolled to find the others.
struct ReplyTargetMenu: View {
    let requests: [String]; let target: String?; let choose: (String?) -> Void
    @State private var choosing = false
    @Environment(AppModel.self) private var model: AppModel?
    private func plain(_ markdown: String) -> String { String(MentionText.plain(MarkdownText.attributed(markdown), goals: model?.goalMentions).characters) }
    var body: some View {
        Button { choosing = true } label: {
            HStack(spacing: 6) {
                Image(systemName: target == nil ? "text.bubble" : "arrowshape.turn.up.left").foregroundStyle(target == nil ? Color.secondary : Color.orange)
                Text(target.map { "Replying to: " + plain($0) } ?? "To: the discussion").lineLimit(1).foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.tertiary)
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("replyTarget")
        .sheet(isPresented: $choosing) {
            NavigationStack {
                List {
                    Section("Open requests") {
                        ForEach(Array(requests.enumerated()), id: \.element) { index, request in
                            row(MentionText(request, links: false), chosen: request == target, id: "replyTarget-\(index)") { choose(request) }
                        }
                    }
                    Section {
                        row(Text("The discussion (no request)"), chosen: target == nil, id: "replyTarget-none") { choose(nil) }
                    }
                }
                .navigationTitle("Reply to").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosing = false } } }
            }
            .presentationDetents([.medium, .large])
        }
    }
    private func row(_ label: some View, chosen: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button { action(); choosing = false } label: {
            HStack(alignment: .firstTextBaseline) {
                label.frame(maxWidth: .infinity, alignment: .leading)
                if chosen { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }
        }
        .tint(.primary)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// The discussion's scrolling (#261), until and after the reader scrolls.
///
/// Until they scroll, the newest post stays at the bottom. `defaultScrollAnchor(.bottom)`
/// alone lost it on opening a goal: the reply box's inset arrives in two steps as the
/// page is pushed, and the second moved the content ~270 pt down, hiding the newest post.
///
/// Once they've scrolled to near the top, `reachedTop` shows earlier posts, and again
/// while they stay there and `key` changes. Not before: the scroll view starts at the top
/// until it settles on the bottom, and a goal opened from the cache read that as reaching
/// the top and grew past its newest post. Before iOS 18 the "Show earlier posts" button does this.
struct DiscussionScrolling: ViewModifier {
    let proxy: ScrollViewProxy; let hasOlder: Bool; let key: [Int]
    var keepPlace = false
    let reachedTop: () async -> Void
    @State private var scrolled = false
    @State private var nearTop = false
    private struct Sizes: Equatable { var content, container, inset: CGFloat; var nearTop: Bool }
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, phase in if phase == .interacting { scrolled = true } }
                .onScrollGeometryChange(for: Sizes.self) {
                    Sizes(content: $0.contentSize.height, container: $0.containerSize.height, inset: $0.contentInsets.bottom, nearTop: $0.contentOffset.y + $0.contentInsets.top < 600)
                } action: { old, new in
                    nearTop = new.nearTop
                    if !scrolled, !keepPlace, (old.content, old.container, old.inset) != (new.content, new.container, new.inset) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .task(id: key + [scrolled && nearTop && hasOlder ? 1 : 0]) { if scrolled, nearTop, hasOlder { await reachedTop() } }
        } else {
            content.task {
                for _ in 0..<3 { try? await Task.sleep(nanoseconds: 200_000_000); proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

/// The line at the bottom of a discussion while its agent works: the Manager tab's (#280) and
/// a goal page's (#302).
struct WorkingLine: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) { ProgressView(); Text(text).foregroundStyle(.secondary) }
            .font(.callout).accessibilityElement(children: .combine)
    }
}

struct Identified<Value>: Identifiable { let value: Value; var id: String { String(describing: value) } }

struct QueuedView: View {
    let command: HostClient.Command; let sending: Bool
    let edit: () -> Void; let delete: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(sending ? "Sending…" : "Waiting to send", systemImage: "clock").font(.caption.bold()).foregroundStyle(.secondary)
                .accessibilityIdentifier("queued")
            if let quoted = command.quotedAction { MentionText(quoted).font(.callout).foregroundStyle(.secondary) }
            Text(command.text ?? command.summary)
            if command.imageCount > 0 { Label(command.imageCount == 1 ? "1 image" : "\(command.imageCount) images", systemImage: "photo").font(.callout).foregroundStyle(.secondary) }
            if !sending {
                HStack {
                    if command.text != nil { Button("Edit", action: edit) }
                    Button("Delete", role: .destructive, action: delete)
                }.buttonStyle(.borderless).font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4])).foregroundStyle(.secondary))
    }
}

struct RefusedView: View {
    let command: HostClient.Command; let message: String; let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Not delivered: \(message)", systemImage: "exclamationmark.triangle").font(.caption.bold()).foregroundStyle(.orange)
            Text(command.text ?? command.summary).textSelection(.enabled)
            Button("Dismiss", action: dismiss).buttonStyle(.borderless).font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A full-screen editor for a longer reply; dictation is the keyboard's microphone.
/// With `attaches`, it takes images too.
struct ReplySheet: View {
    let title: String; let quoted: String?; let initial: String; var attaches = false; let send: (String, [Data]) -> Void
    @State private var text = ""
    @State private var images: [PendingImage] = []
    @State private var imageError: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                if let quoted { Section("Replying to") { MentionText(quoted, links: false) } }
                Section { TextField("Your reply", text: $text, axis: .vertical).lineLimit(6...20).accessibilityIdentifier("replySheetText") }
                if attaches {
                    Section {
                        AttachmentStrip(images: $images, error: $imageError, composing: true)
                        AttachPhotoButton(images: $images, error: $imageError)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { send(text.trimmingCharacters(in: .whitespacesAndNewlines), images.map(\.png)); dismiss() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty)
                }
            }
            .onAppear { text = initial }
        }
    }
}

extension HostAPI.Entry { var listID: String { "entry-" + id } }

extension HostClient.Command {
    var queuedID: String { "queued-" + requestID }
    var refusedID: String { "refused-" + requestID }
    var isMarkSeen: Bool { if case .markSeen = self { true } else { false } }
    /// A goal manager command (#280).
    var isManager: Bool { switch self { case .messageManager, .clearManager: true; default: false } }
    var text: String? {
        switch self { case .reply(let p): p.text; case .replyToAction(let p): p.text; case .messageManager(let p): p.text; default: nil }
    }
    var imageCount: Int {
        switch self {
        case .reply(let p): p.attachments?.count ?? 0; case .replyToAction(let p): p.attachments?.count ?? 0
        case .messageManager(let p): p.attachments?.count ?? 0
        default: 0
        }
    }
    var quotedAction: String? {
        switch self { case .replyToAction(let p): p.action; case .completeAction(let p): p.action; default: nil }
    }
    var summary: String {
        switch self {
        case .completeAction: "Mark done"
        case .setStatus(let p): p.status == "done" ? "Mark the goal as done" : p.status == "active" ? "Reopen the goal" : "Snooze the goal"
        case .setBackground(let p): p.background ? "Move the goal to the background" : "Move the goal out of the background"
        case .dismissBackgroundProblem: "Dismiss background problem"
        case .setGroup(let p): p.groupID == nil ? "Remove the goal from its group" : "Move the goal to a group"
        case .create(let g): "New goal: " + g.title
        case .clearManager: "Clear the goal manager"
        default: ""
        }
    }
    func with(text: String) -> Self {
        switch self {
        case .reply(var p): p.text = text; return .reply(p)
        case .replyToAction(var p): p.text = text; return .replyToAction(p)
        case .messageManager(var p): p.text = text; return .messageManager(p)
        default: return self
        }
    }
}

/// Native approval card shown inside a goal's Needs you section on iPhone.
struct PhoneApprovalCard: View {
    let model: AppModel
    let approval: HostAPI.PendingApproval
    @State private var sending = false
    @State private var error: String?
    @State private var showSimilar = false
    @State private var selectedPattern = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(.orange)
                Text(approval.agentName).font(.subheadline.weight(.semibold))
                Text("·").foregroundStyle(.secondary)
                Text(approval.title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
            }

            if let cmd = approval.command, !cmd.isEmpty {
                Text(cmd)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
            } else if let path = approval.path, !path.isEmpty {
                Text(path)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
            } else if !approval.detail.isEmpty {
                Text(approval.detail).font(.caption.monospaced())
            }

            if approval.bypassSandbox == true {
                Label("Runs outside sandbox", systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(.orange)
            }
            if let reason = approval.reason, !reason.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Allow once") { respond("allow_once") }
                    .buttonStyle(.borderedProminent)
                    .disabled(sending)
                if approval.supportsRuleBuilder == true, let suggestions = approval.suggestions, !suggestions.isEmpty {
                    Button(showSimilar ? "Hide rules" : "Allow similar") {
                        showSimilar.toggle()
                        if selectedPattern.isEmpty { selectedPattern = suggestions.first?.pattern ?? "" }
                    }
                    .buttonStyle(.bordered)
                    .disabled(sending)
                }
                Button("Deny", role: .destructive) { respond("deny") }
                    .buttonStyle(.bordered)
                    .disabled(sending)
                if sending { ProgressView().controlSize(.small) }
            }

            if showSimilar, let suggestions = approval.suggestions, !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Rule", selection: $selectedPattern) {
                        ForEach(suggestions) { item in
                            Text("\(item.label): \(item.pattern)").tag(item.pattern)
                        }
                    }
                    .pickerStyle(.menu)
                    if let warn = approval.chainedWarning {
                        Text(warn).font(.caption2).foregroundStyle(.orange)
                    }
                    HStack(spacing: 8) {
                        Button("This session") { respond("allow_session", rule: selectedPattern) }
                            .buttonStyle(.bordered)
                            .disabled(sending || selectedPattern.isEmpty)
                        Button("Forever") { respond("allow_forever", rule: selectedPattern) }
                            .buttonStyle(.borderedProminent)
                            .disabled(sending || selectedPattern.isEmpty)
                    }
                }
                .padding(.top, 4)
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone-approval-" + approval.id)
    }

    private func respond(_ decision: String, rule: String? = nil) {
        sending = true
        error = nil
        Task {
            error = await model.answerApproval(attentionID: approval.id, decision: decision, rule: rule)
            sending = false
        }
    }
}
