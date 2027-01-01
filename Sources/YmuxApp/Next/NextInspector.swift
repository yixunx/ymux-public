import SwiftUI
import AppKit
import YmuxCore

/// The selected agent’s header above its terminal or Chat UI.
/// Everything else (details, inbox, model, hierarchy) is one click away in the menu.
struct NextAgentInspector: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    @ObservedObject var terminals: TerminalPool
    /// Shows this session instead of the window's selection (the goal manager beside a page, #398).
    var sessionID: String? = nil
    var selectManager: ((String) -> Void)? = nil
    /// False when the host container already renders its own composer below the inspector (e.g. `GoalManagerPanel`).
    var showsFeedComposer: Bool = true
    private var shownID: String? { sessionID ?? workspace.selectedID(model) }
    private var shown: Session? { shownID.flatMap { id in workspaceView.session(id) } }
    /// Shared so the menu bar's Agent menu opens the same sheets.
    @ObservedObject private var sheets = NextAgentSheets.shared
    @State private var first = ""
    /// One query, so the panel redraws when it changes, not with every goal.
    private var attachmentKey: String {
        guard let id = shownID else { return "none" }
        return workspaceView.derived("attachmentKey", id) { view in
            guard let s = view.session(id) else { return "none" }
            return s.id + s.threadID + (s.modelChoice?.id ?? "") + view.connection + (view.host.codexInstanceID ?? "") + String(s.canAttachTerminal) + String(view.attachesTerminalWhenShown(s))
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            if let s = shown { content(s) }
            else { ContentUnavailableView("No agent selected", systemImage: "terminal", description: Text("Choose an agent on the canvas or from a goal.")).frame(maxHeight: .infinity) }
        }
        // The window that shows an agent last has its terminal (#166).
        .onChange(of: shownID, initial: true) { _, id in if let id, let window = workspace?.id { terminals.host(id, in: window) } }
        .task(id: attachmentKey) {
            // Only sessions with a terminal (or one being attached) have anything to detach.
            if !model.view.host.codexConnected { for s in workspaceView.state.sessions where s.provider == .codex && terminals.isAttached(s.id) { terminals.detach(s.id) } }
            // A finished goal's agents stay detached until it's reopened or you press Attach (#158).
            if let s = shown, model.view.canStartWork(provider: s.provider), s.canAttachTerminal, workspaceView.attachesTerminalWhenShown(s) { terminals.attach(s) }
        }
        .sheet(isPresented: Binding(get: { sheets.changingModel != nil }, set: { if !$0 { sheets.changingModel = nil } })) {
            if let id = sheets.changingModel { ChangeModelView(model: model, sessionID: id) }
        }
        .sheet(isPresented: Binding(get: { sheets.inbox != nil }, set: { if !$0 { sheets.inbox = nil } })) {
            if let id = sheets.inbox {
                VStack(spacing: 0) {
                    SessionInbox(model: model, sessionID: id).id(id)
                    HStack { Spacer(); Button("Done") { sheets.inbox = nil }.keyboardShortcut(.defaultAction) }.padding(12)
                }.frame(width: 520, height: 560)
                .background { Button("") { sheets.inbox = nil }.keyboardShortcut(.cancelAction).hidden() }
            }
        }
    }
    private func content(_ s: Session) -> some View {
        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                HarnessGlyph(provider: s.provider)
                    .foregroundStyle(theme.textColor)
                    .frame(width: 24, height: 24).frame(width: 32, height: 32)
                    .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 8))
                    .help(s.provider.title)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(s.provider.title)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        AgentMark(model: model, session: s)
                        if let goalID = workspace.selectedGoalID(model), workspaceView.pinnedSessionID(for: goalID) == s.id {
                            Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).help("Opens with this goal")
                        }
                        Text(name(s)).font(.headline).lineLimit(1).truncationMode(.middle).frame(maxWidth: 360, alignment: .leading).help(name(s))
                    }
                    HStack(spacing: 6) {
                        Text(s.provider.title).font(.caption.weight(.semibold)).foregroundStyle(theme.textColor)
                            .fixedSize().accessibilityHidden(true)
                        ModelChip(session: s, showsProvider: false).layoutPriority(1)
                        // Hide the role when there is only room for an ellipsis.
                        ViewThatFits(in: .horizontal) {
                            Text(role(s)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                .frame(minWidth: 30, idealWidth: 30, maxWidth: 240, alignment: .leading)
                            Color.clear.frame(width: 0, height: 0)
                        }
                        // The watchdog is restarting it (#406): nothing for the user to do.
                        if let note = workspaceView.reconnectNote(s) { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1).layoutPriority(2).help(note) }
                    }
                }
                Spacer(minLength: 4)
                if s.activeTurn != nil {
                    Button { AgentActions.interrupt(model, s) } label: { Image(systemName: "stop.fill") }
                        .help(Shortcuts.help("Interrupt the current turn", .interrupt)).accessibilityLabel("Interrupt")
                }
                Menu { menu(s) } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Agent actions")
                    .popover(isPresented: Binding(get: { sheets.details == s.id }, set: { if !$0 { sheets.details = nil } }), arrowEdge: .bottom) { details(s) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if s.isGoalManager { managerTabs(s) }
                else if let goalID = workspace.selectedGoalID(model) { agentTabs(goalID, current: s) }
            }
            // A side chat looks different from the goal's own agents so it's clear who you're talking to.
            .background(s.isSideChat ? theme.selectionColor.opacity(0.5) : .clear)
            Divider()
            if s.isSideChat { sideChatBar(s); Divider() }
            if !workspaceView.showsNativeFeed(s) { AgentRequestsBar(model: model, session: s) }
            terminal(s)
        }
    }
    /// Reopening only restarts the terminal's client: the conversation and a running turn
    /// carry on. Requests other than command approvals aren't known to survive it, so
    /// it waits until the ones shown above this bar are answered.
    private func staleColorsBar(_ s: Session, startedOnLight: Bool) -> some View {
        let pending = workspaceView.isHeldUp(s.id)
        return HStack {
            Text("This terminal still has \(startedOnLight ? "light" : "dark") theme colors. Reopening Codex updates them and clears any text you haven't sent.")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            Button("Reopen Codex") { terminals.detach(s.id); terminals.attach(s) }.controlSize(.small)
                .disabled(pending || !model.view.canStartWork(provider: s.provider) || s.archived)
                .help(pending ? "Answer the request above first" : "Restarts this terminal's Codex client. The conversation and any running turn continue.")
        }.padding(8)
    }
    @ViewBuilder private func terminal(_ s: Session) -> some View {
        if s.isNewManagerConversation {
            placeholder("New conversation", "The terminal starts when you send the first message.") { EmptyView() }
        } else if s.isHistoryOnly {
            placeholder("Saved history", "This conversation is kept for reference and can't be resumed.") {
                Button("Open saved history") { do { NSWorkspace.shared.open(try model.savedHistoryDirectory(s.id)) } catch { model.ui.errorMessage = error.localizedDescription } }
            }
        } else if s.usesNativeFeed {
            if s.isHibernated, !workspaceView.isOnFinishedGoal(s) {
                hibernated(s)
            } else {
                AgentSessionFeedView(model: model, session: s, showsComposer: showsFeedComposer)
            }
        } else if terminals.views[s.id] != nil, !terminals.shows(s.id, in: workspace?.id) {
            placeholder("Showing in another window", "This agent's terminal is open in another ymux window.") {
                Button("Show Here") { if let window = workspace?.id { terminals.host(s.id, in: window) } }
            }
        } else if let view = terminals.views[s.id] {
            if let error = terminals.errors[s.id] {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("Reconnect") { terminals.detach(s.id); terminals.attach(s) }.controlSize(.small)
                        .disabled(!model.view.canStartWork(provider: s.provider) || s.archived)
                }.padding(8)
            } else if s.provider.colorsAreStale(startedOnLightTerminal: view.startedOnLightTerminal, theme: theme) {
                staleColorsBar(s, startedOnLight: view.startedOnLightTerminal)
            }
            TerminalSurface(terminal: view, owns: { [weak terminals, workspace] in terminals?.shows(s.id, in: workspace?.id) ?? true }).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if s.isHibernated, !workspaceView.isOnFinishedGoal(s) {
            hibernated(s)
        } else if workspaceView.lostConversationIDs.contains(s.id), !workspaceView.isOnFinishedGoal(s) {
            lostConversation(s)
        } else if s.canAttachTerminal || !s.threadID.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(terminals.errors[s.id] ?? (!model.view.canStartWork(provider: s.provider) ? "Not connected" : workspaceView.isOnFinishedGoal(s) ? "Goal is done, so its terminal is closed" : "Terminal not attached")).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Attach") { terminals.attach(s) }.controlSize(.small).disabled(!model.view.canStartWork(provider: s.provider) || s.archived)
                }.padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
                ScrollView { latest(s).padding(14) }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("This agent hasn't started yet.").font(.headline)
                TextEditor(text: $first).font(.body).frame(height: 120).scrollContentBackground(.hidden).padding(6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
                HStack {
                    Spacer()
                    Button("Start") { let text = first; model.ui.perform { try await model.send(s.id, text: text); first = "" } }
                        .buttonStyle(.borderedProminent).disabled(!model.view.host.codexConnected || first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(14).frame(maxHeight: .infinity, alignment: .top)
        }
    }
    private func lostConversation(_ s: Session) -> some View {
        let problem = workspaceView.claudeStartProblems[s.id] ?? "This agent's saved conversation is gone and can't be resumed."
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.attentionColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Conversation unavailable").font(.callout.weight(.medium))
                    Text(problem).font(.caption).foregroundStyle(theme.attentionColor).textSelection(.enabled)
                }
                Spacer()
                if s.coordinatorGoalID != nil {
                    Button("Start New Lead") { AgentActions.startNewLead(model, s) }.controlSize(.small)
                        .help("Replaces this lead. The goal's discussion, workers and updates stay.")
                }
            }.padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            ScrollView { latest(s).padding(14) }
        }
    }
    /// Opening a hibernated agent doesn't start it (#390); Resume does, and so does a key typed here,
    /// which isn't passed on.
    private func hibernated(_ s: Session) -> some View {
        let waking = workspaceView.wakingSessionIDs.contains(s.id), problem = workspaceView.claudeStartProblems[s.id]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "powersleep").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(waking ? "Resuming…" : "Hibernated").font(.callout.weight(.medium))
                    TimelineView(.everyMinute) { _ in
                        Text(waking ? "\(s.provider.title) is starting with this conversation." : workspaceView.hibernationNote(s) ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    if let problem, !waking { Text(problem).font(.caption).foregroundStyle(theme.attentionColor).textSelection(.enabled) }
                }
                Spacer()
                if waking { ProgressView().controlSize(.small) }
                else if workspaceView.lostConversationIDs.contains(s.id), s.coordinatorGoalID != nil {
                    Button("Start New Lead") { AgentActions.startNewLead(model, s) }.controlSize(.small).help("Replaces this lead. The goal's discussion, workers and updates stay.")
                } else { Button("Resume") { AgentActions.resume(model, s) }.controlSize(.small).disabled(!AgentActions.canResume(model, s)).help("Start \(s.provider.title) with this conversation. Any key here does the same.") }
            }.padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            ScrollView { latest(s).padding(14) }
                .background(ResumeKeyView(sessionID: s.id) { if !waking, AgentActions.canResume(model, s) { AgentActions.resume(model, s) } })
                .simultaneousGesture(TapGesture().onEnded {
                    if let window = NSApp.keyWindow, let view = ResumeKeyView.KeyView.shown(s.id, in: window) { window.makeFirstResponder(view) }
                })
        }
    }
    private func latest(_ s: Session) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !s.intent.isEmpty { Text(s.intent).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            LatestOutput(output: model.liveOutput, session: s) { text in
                Text(text.isEmpty ? "No output yet." : text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    private func placeholder<Actions: View>(_ title: String, _ text: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 10) {
            Text(title).font(.headline); Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center); actions()
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func name(_ s: Session) -> String {
        if s.isGoalManager { return workspaceView.managerLabel(s.id) }
        if s.isSideChat { return s.title + " · " + (workspaceView.sideChatGoal(s)?.title ?? "goal") }
        return s.coordinatorGoalID == nil ? s.title : workspaceView.agentName(s)
    }
    @ViewBuilder private func managerTabs(_ current: Session) -> some View {
        let managers = workspaceView.goalManagers
        if managers.count > 1, let selectManager {
            HStack(spacing: 6) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(managers) { manager in
                                let selected = manager.id == current.id
                                Button { selectManager(manager.id) } label: {
                                    Text(workspaceView.managerDescription(manager.id))
                                        .font(.callout.weight(selected ? .semibold : .regular))
                                        .lineLimit(1).frame(maxWidth: 160).padding(.horizontal, 9).padding(.vertical, 4)
                                        .background(selected ? theme.selectionColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.plain).help(workspaceView.managerLabel(manager.id)).id(manager.id)
                            }
                        }.padding(.leading, 14)
                    }.onChange(of: current.id, initial: true) { _, id in proxy.scrollTo(id) }
                }
                Menu {
                    ForEach(managers) { manager in
                        Button(workspaceView.managerDescription(manager.id)) { selectManager(manager.id) }
                    }
                } label: { Image(systemName: "chevron.down.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.trailing, 14)
                    .help("All conversations").accessibilityLabel("All conversations")
            }.padding(.bottom, 8)
        }
    }
    /// One click to any of the goal's agents or side chats; shown when there's more than one.
    @ViewBuilder private func agentTabs(_ goalID: String, current: Session) -> some View {
        // ⇧⌘[ / ⇧⌘] (Agent menu) step through the same tabs.
        let all = AgentActions.tabs(model, goalID: goalID)
        if all.count > 1, all.contains(where: { $0.id == current.id }) {
            // When the tabs don't fit, side chats stay pinned at the end and a menu lists every tab:
            // the overflow can't be scrolled with a mouse wheel (#173).
            // Skip `ViewThatFits` double-layout once there are more tabs than can fit on one line.
            Group {
                if all.count <= 5 {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { ForEach(all) { AgentTabButton(model: model, id: $0.id, selected: $0.id == current.id) } }.padding(.horizontal, 14)
                        overflowAgentTabs(goalID, all: all, current: current)
                    }
                } else {
                    overflowAgentTabs(goalID, all: all, current: current)
                }
            }.padding(.bottom, 8)
        }
    }
    private func overflowAgentTabs(_ goalID: String, all: [AgentTab], current: Session) -> some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    // A lazy stack expands vertically in this bottom inset and takes space from the feed.
                    HStack(spacing: 6) {
                        ForEach(all.filter { !$0.isSideChat }) { AgentTabButton(model: model, id: $0.id, selected: $0.id == current.id).id($0.id) }
                    }.padding(.leading, 14)
                }
                .onChange(of: current.id, initial: true) { _, id in proxy.scrollTo(id) }
            }
            ForEach(all.filter(\.isSideChat)) { AgentTabButton(model: model, id: $0.id, selected: $0.id == current.id) }
            Menu {
                // Their names, as one query: the menu redraws when a name changes, not a status.
                let names = workspaceView.derived("agentTabNames", goalID) { view in
                    AgentActions.tabSessions(view, goalID).map { AgentTabName($0, in: view) }
                }
                ForEach(names) { agent in
                    Button { model.ui.openConversation(agent.id) } label: {
                        if agent.id == current.id { Label(agent.label, systemImage: "checkmark") } else { Text(agent.label) }
                    }
                }
            } label: { Image(systemName: "chevron.down.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.trailing, 14)
                .help("All \(all.count) agents and side chats").accessibilityLabel("All agent tabs")
        }
    }
    /// Sending back is the user's choice: each button asks the chat to write it,
    /// and a discussion note waits below for the user to edit and post.
    @ViewBuilder private func sideChatBar(_ s: Session) -> some View {
        let idle = s.activeTurn == nil && s.activity == "Idle" && model.view.canStartWork(provider: s.provider)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("Post to discussion") { AgentActions.ask(model, s, AgentActions.postToDiscussionPrompt) }
                    .help("The side chat drafts a note; you edit and post it. Posting doesn't notify the lead.")
                Button("Hand to lead") { AgentActions.ask(model, s, AgentActions.handToLeadPrompt) }
                    .help("The side chat writes a message that's posted as yours and delivered to the lead")
                Spacer()
                Button("New side chat") {
                    guard let goalID = s.sideChatGoalID else { return }
                    model.ui.perform { _ = try await model.ui.openSideChat(goalID, fresh: true) }
                }.disabled(!model.view.canStartSideChat)
            }.controlSize(.small).disabled(workspaceView.sideChatGoal(s)?.status == "done").disabled(!idle)
            if let draft = s.sideChatDraft { SideChatDraftBox(model: model, sessionID: s.id, draft: draft).id(draft) }
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }
    private func role(_ s: Session) -> String {
        if s.isSideChat { return "Side chat · " + (model.view.project(for: s)?.name ?? "") }
        if s.isGoalManager { return "Goal manager" }
        if let id = s.coordinatorGoalID, let goal = workspaceView.goal(id) { return "Leads “\(goal.title)”" }
        if s.isStandalone { return "Standalone · " + (model.view.project(for: s)?.name ?? "") }
        if let parent = s.parentID.flatMap({ workspaceView.session($0) }) { return "Helps " + workspaceView.agentName(parent).lowercased() }
        return model.view.project(for: s)?.name ?? ""
    }
    @ViewBuilder private func menu(_ s: Session) -> some View {
        Button("Details…") { sheets.details = s.id }
        let inbox = model.view.sessionInbox(s.id).count
        Button("Inbox" + (inbox > 0 ? " (\(inbox))" : "") + "…") { sheets.inbox = s.id }
        Divider()
        Button("Change model…") { sheets.changingModel = s.id }.disabled(!AgentActions.canChangeModel(s))
        let managers = AgentActions.managers(model, s)
        if !s.isGoalManager, !s.archived, !s.isStandalone {
            Menu("Reports to") {
                ForEach(managers) { manager in
                    Button { AgentActions.assign(model, s, to: manager) } label: {
                        if s.parentID == manager.id { Label(manager.title, systemImage: "checkmark") } else { Text(manager.title) }
                    }
                }
            }
        }
        if let pin = AgentActions.pin(model, s) {
            Button(pin.pinned ? "Unpin from Goal" : "Pin to Goal") { AgentActions.togglePin(model, s) }
        }
        Divider()
        Button("Open project notes") { AgentActions.openNotes(model, s) }
        Button("Reveal workspace in Finder") { AgentActions.reveal(s) }
        Button("Refresh status") { AgentActions.refresh(model, s) }.disabled(!AgentActions.canRefresh(model, s))
        if workspaceView.showsNativeFeed(s), s.provider.canUsePanel, model.supportsFeedReload {
            Button("Reload Feed") { Task { await model.reloadSessionFeed(s.id) } }
        }
        if s.isHibernated {
            Button("Resume") { AgentActions.resume(model, s) }.disabled(!AgentActions.canResume(model, s))
        } else if s.provider.supportsHibernation, !s.isHistoryOnly {
            let blocker = model.hibernateNowBlocker(s.id)
            Button("Hibernate Now") { AgentActions.hibernate(model, s) }.disabled(blocker != nil)
            if let blocker { Text(blocker) }
        }
        if s.provider == .agy, !s.isHistoryOnly, !s.archived {
            let busy = s.activeTurn != nil || workspaceView.attention.contains { $0.sessionID == s.id }
            Button("Open in Antigravity TUI") {
                model.ui.perform { try await model.openInNativeTUI(s.id) }
            }.disabled(busy)
        }
        PanelSwitch(model: model, session: s)
        if terminals.views[s.id] != nil {
            Button("Detach terminal") { terminals.detach(s.id) }.disabled(!AgentActions.canDetach(terminals, s))
        }
        Divider()
        Button(s.archived ? "Unarchive" : "Archive") { AgentActions.archive(model, s) }.disabled(s.isHistoryOnly)
    }
    /// "214k tokens", and for a lead that a fresh one replaces at idle, above what (#314).
    private func contextLine(_ s: Session, _ tokens: Int) -> String {
        let text = ContextUsage.label(tokens) + " tokens"
        guard !s.archived, let id = s.coordinatorGoalID, let goal = workspaceView.goal(id), goal.managerID == s.id,
              workspaceView.startsFreshLead(goal) else { return text }
        return text + " · fresh lead at idle above " + ContextUsage.label(workspaceView.freshLeadThreshold(goal))
    }
    private func details(_ s: Session) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(s.title).font(.headline).textSelection(.enabled)
            LabeledContent("Status", value: workspaceView.statusTitle(of: s))
            LabeledContent("Model", value: s.modelChoice?.label ?? "Codex · provider default")
            LabeledContent("Workspace") { Text(s.workspace).font(.caption.monospaced()).textSelection(.enabled).lineLimit(3) }
            if s.readOnly { LabeledContent("Access", value: "Read-only") }
            if !s.lastOutcome.isEmpty { LabeledContent("Last turn", value: s.lastOutcome) }
            if let tokens = s.contextTokens {
                LabeledContent("Context", value: contextLine(s, tokens))
                    .help("What the model read on its latest call: the conversation so far, its instructions and tool results")
            }
            if let reason = s.replacedReason { LabeledContent("Replaced", value: reason) }
            Divider()
            Text("Latest").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView { latest(s) }.frame(maxHeight: 240)
            if s.unread { Button("Mark as read") { model.acknowledge(s.id) } }
        }.padding(16).frame(width: 380)
    }
}

/// Takes the keys typed at a hibernated agent's placeholder: any of them resumes it, and none
/// reaches the agent. Menu shortcuts and Esc keep their meaning.
struct ResumeKeyView: NSViewRepresentable {
    let sessionID: String
    let resume: () -> Void
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.sessionID = sessionID; view.resume = resume }
    final class KeyView: NSView {
        var sessionID = ""
        var resume: () -> Void = {}
        override var acceptsFirstResponder: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.intersection([.command]).isEmpty, event.keyCode != 53 else { super.keyDown(with: event); return }
            if !event.isARepeat { resume() }
        }
        /// The one shown for an agent in this window, for keyboard focus.
        static func shown(_ sessionID: String, in window: NSWindow) -> KeyView? {
            func find(_ view: NSView) -> KeyView? {
                if let view = view as? KeyView { return view.sessionID == sessionID && !view.isHiddenOrHasHiddenAncestor ? view : nil }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            return window.contentView.flatMap(find)
        }
    }
}

/// The side chat's draft note, edited by the user before it joins the discussion.
private struct SideChatDraftBox: View {
    @LiveModel var model: any WorkspaceHost
    let sessionID: String
    @State private var text: String
    @Environment(\.workspaceTheme) private var theme
    init(model: any WorkspaceHost, sessionID: String, draft: String) {
        _model = LiveModel(wrappedValue: model); self.sessionID = sessionID; _text = State(initialValue: draft)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Note for the discussion").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.body).frame(minHeight: 80, maxHeight: 200).scrollContentBackground(.hidden).padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(theme.surfaceColor))
            HStack {
                Text("Posted as your note. The lead isn't notified.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Discard") { model.discardSideChatDraft(sessionID) }
                Button("Post") {
                    do { try model.postSideChatDraft(sessionID, text: text) } catch { model.ui.errorMessage = error.localizedDescription }
                }.buttonStyle(.borderedProminent).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.controlSize(.small)
        }
    }
}

private struct AgentTabName: Equatable, Identifiable {
    let id: String
    let title: String
    let label: String

    init(_ session: Session, in view: WorkspaceView) {
        id = session.id
        title = session.isSideChat ? session.title : view.agentName(session)
        label = "\(title), \(session.provider.title)"
    }
}

/// One of the agent panel's tabs. It reads only its own agent, so an agent's change redraws
/// its tab, not the strip.
private struct AgentTabButton: View {
    @LiveModel var model: any WorkspaceHost
    @Environment(\.workspaceTheme) private var theme
    let id: String
    let selected: Bool
    var body: some View {
        let view = model.view
        if let agent = view.session(id) {
            let name = AgentTabName(agent, in: view)
            let status = agent.isSideChat ? "Side chat" : view.statusTitle(of: agent)
            Button { model.ui.openConversation(agent.id) } label: {
                HStack(spacing: 5) {
                    if agent.isSideChat { Image(systemName: "text.bubble").font(.caption2) } else { AgentMark(model: model, session: agent) }
                    HarnessGlyph(provider: agent.provider).frame(width: 12, height: 12)
                    Text(name.title).lineLimit(1)
                }
                .opacity(view.showsHibernated(agent) ? 0.6 : 1)
                .font(.caption).padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().fill(selected ? theme.selectionColor : theme.surfaceColor))
                .foregroundStyle(selected ? .primary : .secondary)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).help("\(name.label) · \(status)")
            .accessibilityLabel(name.label)
            .accessibilityValue(status)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}
