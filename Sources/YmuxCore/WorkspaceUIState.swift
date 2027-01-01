import Foundation
#if canImport(Combine)
import Combine
#endif

/// One client's own UI state: what it has selected and the navigation it asks its
/// windows for (docs/architecture.md, "Client state").
///
/// The coordinator is the host. It can't hold this: in the Mac app a remote host's
/// goals are shown too (remote plan, step 6), and every client (each Mac app, the
/// phone) selects and navigates on its own. So the app owns one of these for the
/// coordinator it shows. Its selection is the active window's (#166); the other
/// windows keep theirs in `WindowSelection`s and swap them in with `restore`.
///
/// It tells the host only hints, and the host decides: which sessions to restore
/// first after a restart (`Coordinator.prioritizedSessionIDs`) and which goals are on
/// screen (`Coordinator.reportViewing`). The host tells it what happened to the
/// things it may have selected (`ClientEvent`), and it decides whether to follow.
@MainActor public final class WorkspaceUIState: ObservableObject {
    #if !canImport(Combine)
    public let objectWillChange = ObservableObjectPublisher()  // Combine synthesizes this on macOS
    #endif
    /// The host this is a client of. Unowned: client state never outlives its host, and a
    /// host whose last client is gone must be free to close (and release its data lock).
    public unowned let model: any WorkspaceHost
    /// Names this client in its hints to the host.
    public let clientID = UUID().uuidString

    @Published public var selectedID: String? {
        didSet {
            reconcileGoalSelection(); selectedProjectPath = selected.map { model.view.notesProjectPath(for: $0) }
            if selectedID != oldValue { model.prioritizedSessionIDs = selectedID.map { [$0] } ?? [] }
        }
    }
    @Published public var selectedProjectPath: String?
    @Published public var selectedGoalID: String?
    /// Navigation requests for the active window: show the selected conversation, the
    /// selected goal's discussion, the new-goal page.
    @Published public var conversationRequest = 0
    @Published public var goalDiscussionRequest = 0
    @Published public var newGoalRequest = 0
    /// The side chat each goal was showing when the user left it; reopened on return (#114).
    var lastSideChatIDs: [String: String] = [:]
    /// The goal whose discussion the user is looking at: shown in the key window of the
    /// active app. The host doesn't count agent posts to it as unseen, and showing a goal
    /// marks its updates seen (#200).
    public var viewedGoalID: String? { didSet { if viewedGoalID != oldValue { reportViewing() } } }
    /// The review (guide ID) in front of the user (#247; one review's sidebar item since #309).
    /// The host doesn't count its new replies or version as unseen, and showing it marks them seen.
    public var viewedReviewGuideID: String? { didSet { if viewedReviewGuideID != oldValue { reportViewing() } } }

    /// An action this client took failed: the window shows it. Errors stay with the client
    /// that acted, not with the host (step 6b).
    @Published public var errorMessage: String?
    /// Runs an action and puts its error in `errorMessage`.
    public func perform(_ operation: @escaping () async throws -> Void) {
        let client = clientID
        Task {
            // What the action creates is this client's to select (`ClientRequest`).
            do { try await ClientRequest.$client.withValue(client) { try await operation() } } catch { self.errorMessage = error.localizedDescription }
        }
    }

    public init(model: any WorkspaceHost) {
        self.model = model
        // Weak: a listener whose client is gone does nothing.
        _ = model.addClientListener(client: clientID) { [weak self] event in self?.follow(event) }
    }

    /// A body that reads it redraws when this agent changes, not when any does.
    public var selected: Session? { selectedID.flatMap { model.view.session($0) } }

    private func reportViewing() {
        model.reportViewing(client: clientID, goals: viewedGoalID.map { [$0] } ?? [], reviews: viewedReviewGuideID.map { [$0] } ?? [])
    }

    /// What the host did that this client's selection follows.
    private func follow(_ event: ClientEvent) {
        switch event {
        case .reviewsDeleted: break
        case .connected:
            // The archived lead is still the selected finished goal's history.
            if let id = selectedGoalID, let goal = model.view.goal(id), goal.status == "done",
               let selected, model.view.displayedLead(goal)?.id == selected.id { return }
            if selected == nil || selected?.archived == true { selectedID = model.view.topManager?.id ?? model.view.state.sessions.first(where: { !$0.archived })?.id }
        case .sessionCreated(let id, let select):
            if select { selectedID = id }
        case .sessionArchived(let id, let goalLead):
            // An archived session leaves the goal's agent tabs; show the goal's lead instead (#128).
            if selectedID == id, let goalLead { selectedID = goalLead }
        case .goalLeadReplaced(let goalID, let previousLead):
            if selectedGoalID == goalID && (selectedID == previousLead || selectedID == nil) { selectGoal(goalID) }
        case .goalProjectsChanged(let goalID):
            if selectedGoalID == goalID, let goal = model.view.state.goals?.first(where: { $0.id == goalID }) { selectedProjectPath = model.view.goalProjectIDs(goal).first }
        }
    }

    // MARK: Selection and navigation

    public var highlightedGoalIDs: Set<String> {
        if let id = selectedGoalID, model.view.state.goals?.contains(where: { $0.id == id }) == true { return [id] }
        guard let session = selected else { return [] }
        if let id = session.goalID { return [id] }
        guard session.manager else { return [] }
        let led = (model.view.state.goals ?? []).filter { (goal: Goal) -> Bool in goal.managerID == session.id && goal.status != "done" }
        return Set(led.map(\.id))
    }
    public var relatedSessionIDs: Set<String> { highlightedGoalIDs.reduce(into: Set<String>()) { $0.formUnion(model.view.goalSessionIDs($1)) } }

    public func selectGoal(_ id: String) {
        guard let goal = model.view.state.goals?.first(where: { $0.id == id }) else { return }
        if let current = selectedGoalID, current != id {
            lastSideChatIDs[current] = selected.flatMap { $0.sideChatGoalID == current ? $0.id : nil }
        }
        if selectedGoalID != id, let chat = lastSideChatIDs[id], model.view.sideChats(id).contains(where: { $0.id == chat }) {
            selectedID = chat; selectedGoalID = id; selectedProjectPath = model.view.goalProjectIDs(goal).first
            return
        }
        let currentBelongs = selected.map { session in
            !session.archived && model.view.goalContainsSession(id, sessionID: session.id)
        } ?? false
        if selectedGoalID != id, let pinned = model.view.pinnedSessionID(for: id) { selectedID = pinned }
        else if !currentBelongs { selectedID = goal.managerID }
        selectedGoalID = id
        selectedProjectPath = model.view.goalProjectIDs(goal).first
    }
    func reconcileGoalSelection() {
        guard let session = selected else { selectedGoalID = nil; return }
        if let id = selectedGoalID, model.view.goalContainsSession(id, sessionID: session.id) { return }
        selectedGoalID = session.goalID
    }
    /// The agent a goal's agent panel shows: the selected one when it's one of the goal's
    /// (a canvas card, an agent tab or a question selects it), else the goal's lead, else
    /// its first agent. A remote goal's panel follows this, as the local panel follows
    /// `selected` (#275).
    public func shownAgent(inGoal goalID: String) -> Session? {
        let view = model.view
        if let session = selected, !session.archived, view.goalContainsSession(goalID, sessionID: session.id) { return session }
        let agents = view.goalCanvasSessions(goalID).filter { !$0.isHistoryOnly }
        let leadID: String? = view.state.goals?.first { $0.id == goalID }?.managerID
        if let lead = agents.first(where: { $0.id == leadID }) { return lead }
        if let lead = view.state.sessions.first(where: { $0.id == leadID && !$0.archived }) { return lead }
        return agents.first
    }
    public func openConversation(_ id: String) {
        guard model.view.state.sessions.contains(where: { $0.id == id }) else { return }
        selectedID = id; conversationRequest += 1
    }
    public func openGoalDiscussion(_ id: String) { selectGoal(id); goalDiscussionRequest += 1 }
    public func openNewGoal() { newGoalRequest += 1 }
    /// Replaces any unfinished draft with a fresh one in `project` and opens it (#130).
    public func openNewGoal(project: String) throws {
        try model.discardNewGoalDraft()
        model.stageNewGoalDraft(NewGoalDraft(project: project))
        newGoalRequest += 1
    }
    /// The Mac owns the composer draft, including side goals started on remote hosts.
    public func openNewSideGoal(from originID: String, projectIDs: [String]) throws {
        guard let coordinator = model as? Coordinator else { throw YmuxError.message("Open the side goal from the Mac workspace") }
        try coordinator.startSideGoalDraft(from: originID, projectIDs: projectIDs)
        openNewGoal()
    }
    /// The same draft, for the composer beside an Inbox item (#398): the New Goal page isn't asked for.
    public func startNewSideGoal(from originID: String, projectIDs: [String]) throws {
        guard let coordinator = model as? Coordinator else { throw YmuxError.message("Open the side goal from the Mac workspace") }
        try coordinator.startSideGoalDraft(from: originID, projectIDs: projectIDs)
    }
    /// New goal beside an Inbox item whose goal is on `host` (#398): a side goal of it, made on that
    /// host next to its source, linked both ways. A remote host whose ymux can't make side goals
    /// gets an ordinary draft instead (a side goal draft left for that goal stops being one), and
    /// the returned note says why. Nil when it's a side goal.
    @discardableResult public func startNewGoal(besideGoal goalID: String, projectIDs: [String], on host: any WorkspaceHost) throws -> String? {
        guard let coordinator = model as? Coordinator else { throw YmuxError.message("Open the side goal from the Mac workspace") }
        if let remote = host as? RemoteHost, !remote.canCreateSideGoal {
            if coordinator.newGoalDraft().spunOffFrom == goalID { try coordinator.detachSideGoalDraft() }
            return "Not a side goal: update ymux on \(remote.config.name) to link it to its goal."
        }
        try coordinator.startSideGoalDraft(from: goalID, projectIDs: projectIDs)
        return nil
    }
    /// Makes the draft an ordinary goal, keeping what was written (#398).
    public func detachNewSideGoal() throws {
        guard let coordinator = model as? Coordinator else { throw YmuxError.message("Change the draft from the Mac workspace") }
        try coordinator.detachSideGoalDraft()
    }
    /// Project navigation works even when the project has no session or goal.
    @discardableResult public func selectProject(_ id: String, includeArchived: Bool = false) -> Bool {
        guard model.view.projects.contains(where: { $0.id == id }) else { return false }
        let sessions = model.view.state.sessions.filter { $0.projectID == id && (includeArchived || !$0.archived) }
        if !sessions.contains(where: { $0.id == selectedID }) { selectedID = sessions.first?.id }
        selectedGoalID = nil; selectedProjectPath = id
        return true
    }
    /// The goal's project to show in Obsidian: the one opened from its folder menu while
    /// the goal is selected, otherwise its primary project (#144).
    public func goalNotesProjectPath(_ id: String) -> String? {
        guard let goal = model.view.state.goals?.first(where: { $0.id == id }) else { return nil }
        let ids = model.view.goalProjectIDs(goal)
        if selectedGoalID == id, let path = selectedProjectPath, ids.contains(path) { return path }
        return ids.first
    }
    public func openGoalProject(_ id: String, projectID: String) {
        guard let goal = model.view.state.goals?.first(where: { $0.id == id }), model.view.goalProjectIDs(goal).contains(projectID) else { return }
        selectGoal(id); selectedProjectPath = projectID
    }
    /// Opens the current quick chat, creating it in the configured project when needed.
    public func openQuickChat(conversationID: String? = nil) async throws -> String {
        let id: String
        if let conversationID {
            guard model.view.quickChat(conversationID) != nil else { throw YmuxError.message("That quick chat is closed.") }
            id = conversationID
        } else { id = try await model.quickChatSession() }
        openConversation(id)
        return id
    }
    /// Opens the goal's newest side chat, or starts one (always, when `fresh`).
    public func openSideChat(_ goalID: String, fresh: Bool = false) async throws -> String {
        let id = try await model.sideChatSession(goalID, fresh: fresh)
        openConversation(id)
        return id
    }

    // MARK: Windows (#166)

    /// What one workspace window has selected. This object's selection is the active
    /// window's; a window keeps its own while another is active.
    public struct WindowSelection: Equatable {
        public var sessionID: String?, goalID: String?, projectPath: String?
        public init(sessionID: String? = nil, goalID: String? = nil, projectPath: String? = nil) { self.sessionID = sessionID; self.goalID = goalID; self.projectPath = projectPath }
    }
    public var windowSelection: WindowSelection { WindowSelection(sessionID: selectedID, goalID: selectedGoalID, projectPath: selectedProjectPath) }
    /// Takes a window's selection back exactly, without asking any window to
    /// navigate (no goal or conversation request) and without the goal-switch
    /// bookkeeping `selectGoal` does.
    public func restore(_ selection: WindowSelection) {
        if selectedID != selection.sessionID { selectedID = selection.sessionID }
        if selectedGoalID != selection.goalID { selectedGoalID = selection.goalID }
        if selectedProjectPath != selection.projectPath { selectedProjectPath = selection.projectPath }
    }
}

/// Something the host did that a client's selection may follow. The host reports it
/// to every client; each decides for its own selection.
/// The client an action runs for: `WorkspaceUIState.perform` sets it, so a session the
/// action creates is selected in that client only.
public enum ClientRequest {
    @TaskLocal public static var client: String?
}

public enum ClientEvent: Equatable, Sendable {
    /// The host connected to Codex; a client with nothing (or an archived agent) selected picks one.
    case connected
    /// A session was created; `select` when the client that asked for it wants it selected.
    case sessionCreated(String, select: Bool)
    /// A session was archived; `goalLead` is its goal's lead, if that's another, unarchived session.
    case sessionArchived(String, goalLead: String?)
    /// The goal's owner deleted these reviews.
    case reviewsDeleted(Set<String>)
    /// A goal got a new lead; the previous one was `previousLead`.
    case goalLeadReplaced(goalID: String, previousLead: String)
    /// A goal's projects changed (its primary may be another).
    case goalProjectsChanged(String)
}

@MainActor extension Coordinator {
    /// Registers a client's listener for `ClientEvent`s; returns its token.
    public func addClientListener(client: String = "", _ listener: @escaping (ClientEvent) -> Void) -> UUID {
        let token = UUID(); clientListeners.append((token, client, listener)); return token
    }
    public func removeClientListener(_ token: UUID) { clientListeners.removeAll { $0.0 == token } }
    func tellClients(_ event: ClientEvent) {
        // A new session to select is selected only by the client that asked for it.
        if case .sessionCreated(let id, true) = event, let requester = ClientRequest.client {
            for (_, client, listener) in clientListeners { listener(.sessionCreated(id, select: client == requester)) }
            return
        }
        for (_, _, listener) in clientListeners { listener(event) }
    }

    /// A client's report of the goals whose discussion it shows and the reviews (guide IDs,
    /// #309) it shows. Newly shown ones have their updates or replies marked seen; posts to a
    /// goal, and replies and versions in a review, that any client shows don't count as
    /// unseen (#200, #247).
    public func reportViewing(client: String, goals: Set<String>, reviews: Set<String>) {
        let before = viewing[client] ?? ([], [])
        viewing[client] = goals.isEmpty && reviews.isEmpty ? nil : (goals, reviews)
        for id in goals.subtracting(before.goals).sorted() { markGoalUpdatesSeen(id) }
        for id in reviews.subtracting(before.reviews).sorted() { markReviewGuideSeen(id) }
    }
    /// Whether some client shows this goal's discussion.
    public func isGoalViewed(_ id: String) -> Bool { viewing.values.contains { $0.goals.contains(id) } }
    /// Whether some client shows this review (#309).
    public func isReviewGuideViewed(_ guideID: String) -> Bool { viewing.values.contains { $0.reviews.contains(guideID) } }

    public func reportReviewDraft(guideID: String, hasText: Bool) {
        if hasText, reviewGuide(guideID) != nil { reviewDrafts.insert(guideID) }
        else { reviewDrafts.remove(guideID) }
    }

    func hasUnsentReviewDraft(_ guideID: String) -> Bool {
        reviewDrafts.contains(guideID) || remoteReviewDrafts.values.contains { $0.contains(guideID) }
    }

}

extension WorkspaceView {
    func goalContainsSession(_ goalID: String, sessionID: String) -> Bool {
        goalSessionIDs(goalID).contains(sessionID) || goalCanvasSessions(goalID, includeArchived: true).contains { $0.id == sessionID }
            || state.sessions.contains { $0.id == sessionID && $0.sideChatGoalID == goalID }
    }
}
