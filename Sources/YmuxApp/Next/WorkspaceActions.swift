import SwiftUI
import AppKit
import YmuxCore
import YmuxProtocol
import YmuxCanvas

/// Goal actions shared by the goal ⋯ menu, the sidebar context menu and the
/// menu bar's Goal menu. Each reads the live goal when it runs (#121).
@MainActor enum GoalActions {
    static func goal(_ model: any WorkspaceHost, _ id: String?) -> Goal? { id.flatMap { id in model.view.goal(id) } }
    private static func run(_ model: any WorkspaceHost, _ action: () throws -> Void) { do { try action() } catch { model.ui.errorMessage = error.localizedDescription } }
    private static func with(_ model: any WorkspaceHost, _ id: String, _ action: (Goal) -> Void) {
        guard let goal = goal(model, id) else { model.ui.errorMessage = "That goal is no longer available."; return }
        action(goal)
    }

    static func showLead(_ model: any WorkspaceHost, _ id: String) { with(model, id) { model.ui.openConversation($0.managerID) } }
    static func delegate(_ model: any WorkspaceHost, _ id: String) {
        with(model, id) { live in model.ui.perform { _ = try await model.delegateGoal(live.id, expectedRevision: live.revision) } }
    }
    static func requestUpdate(_ model: any WorkspaceHost, _ id: String) { run(model) { try model.requestGoalReview(id) } }
    static func newGoal(_ model: any WorkspaceHost, inProject project: String) { run(model) { try model.ui.openNewGoal(project: project) } }
    @discardableResult static func copyLink(_ model: any WorkspaceHost, _ id: String, entryID: String? = nil, to board: NSPasteboard = .general) -> Bool {
        guard let goal = goal(model, id), let url = GoalReference.url(id, entryID: entryID) else { return false }
        if let entryID, !model.view.goalLedger(id).contains(where: { $0.id == entryID && $0.deletedAt == nil }) { return false }
        board.clearContents()
        guard board.setString(GoalReference.markdownLink(title: goal.title, id: id, entryID: entryID), forType: .string) else { return false }
        board.setString(url.absoluteString, forType: .URL)
        return true
    }
    static func newSideGoal(_ model: any WorkspaceHost, _ id: String) {
        with(model, id) { goal in
            let local = RemoteHosts.shared.localModel ?? model
            run(local) { try local.ui.openNewSideGoal(from: id, projectIDs: model.view.goalProjectIDs(goal)) }
        }
    }
    /// Every Mark as Done goes through here: the toolbar, the goal and sidebar menus and ⇧⌘D.
    /// Move to Background and Move out of Background (#279).
    static func setBackground(_ model: any WorkspaceHost, _ id: String, _ background: Bool) {
        run(model) { try model.setGoalBackground(id, background) }
    }
    /// Start a Fresh Lead When Idle (#314).
    static func setFreshLead(_ model: any WorkspaceHost, _ id: String, on: Bool? = nil, threshold: Int? = nil) {
        run(model) { try model.setGoalFreshLead(id, on, threshold: threshold) }
    }
    /// A common time from the Snooze submenu (#331), snoozed at once. The time is worked out again
    /// when chosen, in case the menu was built a while ago (In 1 Hour then still means an hour).
    static func snooze(_ model: any WorkspaceHost, _ id: String, _ option: SnoozeOption, inbox: InboxController? = nil) {
        let until = SnoozeOptions.options().first { $0.kind == option.kind }?.date ?? option.date
        snooze(model, id, until: until, inbox: inbox)
    }
    static func snooze(_ model: any WorkspaceHost, _ id: String, until: Date, inbox: InboxController?) {
        if inbox?.snooze(goalID: id, on: model, until: until) == true { return }
        run(model) { try model.setGoalStatus(id, status: "snoozed", until: until) }
    }
    static func setStatus(_ model: any WorkspaceHost, _ id: String, _ status: String) {
        if status == "done" { markDone(model, id) } else { run(model) { try model.setGoalStatus(id, status: status) } }
    }
    /// Asks what to do with the goal's agents first when any are running (#269); otherwise,
    /// and when the goal can't be marked done yet (its error says why), marks it done.
    static func markDone(_ model: any WorkspaceHost, _ id: String) {
        guard let goal = goal(model, id), goal.status != "done", !model.agentsRunning(finishing: id).isEmpty,
              !model.view.goalDescendants(id).contains(where: { $0.status != "done" }) else {
            run(model) { try model.setGoalStatus(id, status: "done") }; return
        }
        NextGoalSheets.shared.present(.finish, goal, host: model)
    }
    /// Opens the goal's project workspace in Obsidian again, e.g. after switching it there by hand (#144).
    static func openInObsidian(_ model: any WorkspaceHost, _ id: String) {
        guard let path = model.ui.goalNotesProjectPath(id) else { model.ui.errorMessage = "This goal has no project yet."; return }
        openInObsidian(model, projectPath: path)
    }
    /// A remote host's project opens as its synced copy in this Mac's vault (#276).
    static func openInObsidian(_ model: any WorkspaceHost, projectPath: String) {
        var path = projectPath
        if let remote = model as? RemoteHost {
            switch RemoteHosts.shared.obsidianVaults.project(remotePath: projectPath) {
            case .found(let local): path = local
            case .missing(let expected):
                model.ui.errorMessage = "This project isn't in your Obsidian vault yet. ymux expected \(expected), the copy of \(projectPath) on \(remote.config.name). Try again once your vault sync brings it over."
                return
            case .notFound:
                model.ui.errorMessage = "ymux couldn't find this project in your Obsidian vault. It looks for \(projectPath) on \(remote.config.name) at the same place inside a vault on this Mac, and none has it."
                return
            }
        }
        if let target = ObsidianProjectTarget.resolve(projectPath: path) { NSWorkspace.shared.open(target.url) }
        else { model.ui.errorMessage = "This project is outside your Obsidian vault." }
    }
    /// Shown by the goal's own host's sheet host, now that every host's goals are in one sidebar (#274).
    static func present(_ kind: NextGoalSheets.Kind, _ model: any WorkspaceHost, _ id: String, inbox: InboxController? = nil) {
        with(model, id) { NextGoalSheets.shared.present(kind, $0, host: model, inbox: inbox) }
    }

    private struct PeersCacheKey: Equatable {
        let localID: ObjectIdentifier
        let localRebuilds: Int
        let remoteRebuilds: [Int]
        let hostIndex: Int
        let goalID: String
    }
    private static var peersCache: (key: PeersCacheKey, peers: [String])?

    /// Move Up/Down: the goal's key in the sidebar order (`SidebarOrder`), the keys of the
    /// siblings it's shown with (`MergedSidebar.peers`, inside its group when it has one),
    /// and this Mac's coordinator, which keeps every host's order (#278).
    private static func placement(_ model: any WorkspaceHost, _ goal: GoalSummary) -> (key: String, peers: [String], local: Coordinator)? {
        let remotes = RemoteHosts.shared
        guard let local = (model as? Coordinator) ?? remotes.localModel else { return nil }
        var index = 0, hostID: String?
        if let remote = model as? RemoteHost {
            guard let i = remotes.hosts.firstIndex(where: { $0 === remote }) else { return nil }
            index = i + 1; hostID = remote.config.id
        }
        let cacheKey = PeersCacheKey(
            localID: ObjectIdentifier(local),
            localRebuilds: local.projection.rebuilds,
            remoteRebuilds: remotes.hosts.map(\.projection.rebuilds),
            hostIndex: index,
            goalID: goal.id
        )
        let peers: [String]
        if let cached = peersCache, cached.key == cacheKey {
            peers = cached.peers
        } else {
            let hosts = remotes.sidebarHosts(local: local.projection)
            peers = MergedSidebar.peers(hosts, host: index, goal: goal.id)
            peersCache = (cacheKey, peers)
        }
        return (SidebarOrder.key(host: hostID, goal: goal.id), peers, local)
    }
    static func canMove(_ model: any WorkspaceHost, _ goal: GoalSummary, _ direction: Int) -> Bool {
        guard goal.status != "done", let place = placement(model, goal), let index = place.peers.firstIndex(of: place.key) else { return false }
        return place.peers.indices.contains(index + direction)
    }
    static func move(_ model: any WorkspaceHost, _ goal: GoalSummary, _ direction: Int) {
        guard let place = placement(model, goal) else { return }
        run(place.local) { try place.local.moveGoal(place.key, direction: direction, among: place.peers) }
    }

    /// Marks the reply box's target request done, keeping any draft text.
    static func completeReplyTarget(_ model: any WorkspaceHost, _ id: String) {
        var draft = model.goalLedgerDraft(id)
        guard let action = draft.action else { return }
        run(model) {
            try model.completeHumanAction(id, action: action)
            draft.action = nil; model.stageGoalLedgerDraft(id, draft: draft)
            NotificationCenter.default.post(name: .composerReload, object: id)
        }
    }
    /// ⌘R in the reply box (#228): it answers the goal's next request, then no
    /// request, then the first again. The text stays.
    static func cycleReplyTarget(_ model: any WorkspaceHost, _ id: String) {
        guard let goal = goal(model, id), goal.status != "done", !goal.humanActions.isEmpty else { NSSound.beep(); return }
        var draft = model.goalLedgerDraft(id)
        draft.action = ReplyTargetCycle.next(after: replyTarget(model, id), requests: goal.humanActions)
        model.stageGoalLedgerDraft(id, draft: draft)
        // The page reloads the draft (text unchanged) and keeps the reply box focused.
        NotificationCenter.default.post(name: .composerReply, object: id)
    }
    /// Goal → Reply to a Request… (#140): a menu of the goal's open requests at the reply box. Choosing
    /// one makes the reply answer it, keeping what's typed, as its Reply button
    /// does (a subgoal's request opens the subgoal). 1–9 choose, 0 clears.
    static func chooseReplyTarget(_ model: any WorkspaceHost, _ id: String, in window: NSWindow) {
        guard let goal = goal(model, id) else { return }
        let sources = model.view.goalActionSources(goal)
        let choices = ReplyTargetChoice.choices(goalID: id, requests: sources.map { ($0.goal.id, $0.goal.title, $0.action) }, current: replyTarget(model, id))
        guard !choices.isEmpty else { return }
        let menu = NSMenu(title: "Reply to")
        menu.addItem(.sectionHeader(title: "Reply to"))
        for choice in choices {
            if choice.action == nil { menu.addItem(.separator()) }
            let title = choice.action.map { GoalMentionHosts.shared.plain($0, on: model) }.map { text in text.count > 90 ? String(text.prefix(89)) + "…" : text } ?? "No request (reply to the discussion)"
            let item = NSMenuItem(title: title, action: #selector(ReplyTargetPicker.choose(_:)), keyEquivalent: choice.key)
            item.keyEquivalentModifierMask = []
            item.target = ReplyTargetPicker.shared; item.representedObject = choice.action.map { [choice.subgoalID ?? id, $0] } ?? [id]
            item.state = choice.current ? .on : .off
            if let title = choice.subgoalTitle { item.toolTip = "From subgoal · " + title; item.badge = NSMenuItemBadge(string: title) }
            menu.addItem(item)
        }
        ReplyTargetPicker.shared.model = model
        // At the reply box, so the menu appears where you're typing.
        let editor = (window.firstResponder as? AttachmentTextView) ?? (window.contentView.map(WorkspaceKeyboard.descendants) ?? []).compactMap { $0 as? AttachmentTextView }.first { !$0.isHiddenOrHasHiddenAncestor }
        if let editor, let scroll = editor.enclosingScrollView {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: scroll.bounds.height + 4), in: scroll)
        } else if let content = window.contentView {
            menu.popUp(positioning: nil, at: NSPoint(x: content.bounds.midX - 160, y: content.bounds.midY), in: content)
        }
    }
    fileprivate static func setReplyTarget(_ model: any WorkspaceHost, goalID: String, action: String?, from id: String) {
        var draft = model.goalLedgerDraft(goalID); draft.action = action
        model.stageGoalLedgerDraft(goalID, draft: draft)
        // The page reloads the draft (text unchanged) and focuses the reply box.
        if goalID == id { NotificationCenter.default.post(name: .composerReply, object: goalID) } else { model.ui.openGoalDiscussion(goalID) }
    }
    static func replyTarget(_ model: any WorkspaceHost, _ id: String?) -> String? {
        guard let id, let goal = goal(model, id), goal.status != "done", let action = model.goalLedgerDraft(id).action, goal.humanActions.contains(action) else { return nil }
        return action
    }
}

/// The agent panel's sheets and popover, so the Agent menu can open them too.
@MainActor final class NextAgentSheets: ObservableObject {
    static let shared = NextAgentSheets()
    @Published var changingModel: String?
    @Published var inbox: String?
    @Published var details: String?
}

/// The menu item that moves an agent between its terminal and the panel, here or on a remote host.
struct PanelSwitch: View {
    let model: any WorkspaceHost
    let session: Session
    var body: some View {
        if session.provider.canUsePanel, !session.isHistoryOnly, !session.archived {
            let blocker = model.headlessBlocker(session.id), panel = session.headless == true, id = session.id
            Button(panel ? "Switch to \(session.provider.title) Terminal" : "Switch to Panel") {
                model.ui.perform { try await model.setHeadless(id, !panel) }
            }.disabled(blocker != nil)
            if let blocker { Text(blocker) }
        }
    }
}

/// Agent actions shared by the agent panel's ⋯ menu, its side-chat bar and tabs,
/// and the menu bar's Agent menu.
@MainActor enum AgentActions {
    static let postToDiscussionPrompt = "Draft a short note for the goal discussion with what we found in this chat."
    static let handToLeadPrompt = "Hand this to the goal's lead: write a self-contained message with what we discussed and what I'd like done."
    private static func run(_ model: any WorkspaceHost, _ action: () throws -> Void) { do { try action() } catch { model.ui.errorMessage = error.localizedDescription } }

    static func interrupt(_ model: any WorkspaceHost, _ s: Session) { let id = s.id; model.ui.perform { try await model.interrupt(id) } }
    static func canChangeModel(_ s: Session) -> Bool { !s.archived }
    static func managers(_ model: any WorkspaceHost, _ s: Session) -> [Session] {
        guard !s.isGoalManager, !s.archived, !s.isStandalone else { return [] }
        let sessions = model.view.state.sessions, parents = Hierarchy.parents(sessions)
        return sessions.filter { $0.manager && !$0.archived && $0.id != s.id && !Hierarchy.isDescendant($0.id, of: s.id, parents: parents) }
    }
    static func assign(_ model: any WorkspaceHost, _ s: Session, to manager: Session) {
        run(model) { try model.assignManager(s.id, parentID: manager.id, expectedRevision: s.revision) }
    }
    /// The goal the agent can be pinned to, and whether it is pinned.
    static func pin(_ model: any WorkspaceHost, _ s: Session) -> (goalID: String, pinned: Bool)? {
        guard let goalID = model.ui.selectedGoalID else { return nil }
        // A query of its own, so the agent panel's menu redraws when this agent's pin changes,
        // not when any goal or agent does.
        let id = s.id
        guard let pinned = model.view.derived("agentPin", goalID + "|" + id, { view -> Bool? in
            guard view.goalCanvasSessions(goalID).contains(where: { $0.id == id }) else { return nil }
            return view.state.goalPinnedSessionIDs?[goalID] == id
        }) else { return nil }
        return (goalID, pinned)
    }
    static func togglePin(_ model: any WorkspaceHost, _ s: Session) {
        guard let pin = pin(model, s) else { return }
        run(model) { try model.pinSession(pin.pinned ? nil : s.id, forGoal: pin.goalID) }
    }
    static func openNotes(_ model: any WorkspaceHost, _ s: Session) { GoalActions.openInObsidian(model, projectPath: model.view.notesProjectPath(for: s)) }
    static func reveal(_ s: Session) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.workspace)]) }
    static func canRefresh(_ model: any WorkspaceHost, _ s: Session) -> Bool { model.view.canStartWork(provider: s.provider) && !s.isHistoryOnly }
    static func refresh(_ model: any WorkspaceHost, _ s: Session) { let id = s.id; model.ui.perform { try await model.refresh(id) } }
    static func canResume(_ model: any WorkspaceHost, _ s: Session) -> Bool { s.isHibernated && !model.view.wakingSessionIDs.contains(s.id) && model.view.canStartWork(provider: s.provider) }
    static func resume(_ model: any WorkspaceHost, _ s: Session) { let id = s.id; model.ui.perform { try await model.wake(id, for: .user) } }
    static func startNewLead(_ model: any WorkspaceHost, _ s: Session) { run(model) { try model.startNewLead(insteadOf: s.id) } }
    static func hibernate(_ model: any WorkspaceHost, _ s: Session) { let id = s.id; model.ui.perform { try await model.hibernateNow(id) } }
    static func canDetach(_ terminals: TerminalPool, _ s: Session) -> Bool { terminals.views[s.id] != nil && !(s.provider.terminalHosted && s.activeTurn != nil) }
    static func archive(_ model: any WorkspaceHost, _ s: Session) { run(model) { try model.archiveSettledSession(s.id) } }

    /// Side-chat buttons are available when the chat is idle and its goal isn't done.
    static func sideChatReady(_ model: any WorkspaceHost, _ s: Session) -> Bool {
        s.isSideChat && s.activeTurn == nil && s.activity == "Idle" && model.view.canStartWork(provider: s.provider) && model.view.sideChatGoal(s)?.status != "done"
    }
    static func ask(_ model: any WorkspaceHost, _ s: Session, _ text: String) { let id = s.id; model.ui.perform { try await model.send(id, text: text) } }

    /// The agent tabs under the panel's header: the goal's owner first (even the
    /// goal manager, which isn't on the canvas), its agents, then side chats.
    /// A body that reads them redraws when these agents change, not when any does.
    /// Which agents they are, not how they are: a tab reads its own agent, so one agent's
    /// change redraws its tab, not the strip.
    static func tabs(_ model: any WorkspaceHost, goalID: String) -> [AgentTab] {
        model.view.derived("agentTabs", goalID) { view in tabSessions(view, goalID).map { AgentTab(id: $0.id, isSideChat: $0.isSideChat) } }
    }
    /// The agents behind the tabs, worked out from `view`; for a query (`WorkspaceView.derived`).
    static func tabSessions(_ view: WorkspaceView, _ goalID: String) -> [Session] {
        let all = view.goalCanvasSessions(goalID).filter { !$0.isHistoryOnly }
        let ownerID = view.goal(goalID)?.managerID
        let owner = ownerID.flatMap { view.session($0) }.flatMap { !$0.archived && !$0.isHistoryOnly ? $0 : nil }
        let agents = owner.map { o in all.filter { $0.id != o.id } } ?? all
        return (owner.map { [$0] } ?? []) + agents + view.sideChats(goalID)
    }
    /// The neighbouring tab, wrapping around; nil when there's nothing to switch to.
    static func adjacentTab(_ model: any WorkspaceHost, step: Int) -> Session? {
        guard let goalID = model.ui.selectedGoalID, let current = model.ui.selectedID else { return nil }
        let all = tabs(model, goalID: goalID)
        guard all.count > 1, let index = all.firstIndex(where: { $0.id == current }) else { return nil }
        return model.view.session(all[(index + step + all.count) % all.count].id)
    }
}

/// One of a goal's agent tabs (`AgentActions.tabs`).
struct AgentTab: Equatable, Identifiable {
    let id: String
    let isSideChat: Bool
}

/// The Reply to a Request… menu's target: [goal ID, request] or [goal ID] for no request.
@MainActor final class ReplyTargetPicker: NSObject {
    static let shared = ReplyTargetPicker()
    weak var model: (any WorkspaceHost)?
    @objc func choose(_ item: NSMenuItem) {
        guard let model, let parts = item.representedObject as? [String], let goalID = parts.first, let current = model.ui.selectedGoalID else { return }
        GoalActions.setReplyTarget(model, goalID: goalID, action: parts.count > 1 ? parts[1] : nil, from: current)
    }
}
