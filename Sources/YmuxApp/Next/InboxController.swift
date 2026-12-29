import SwiftUI
import Combine
import YmuxCore
import YmuxProtocol

/// Inbox mode in one window (#376; docs/inbox.md): `InboxSession` with the app's hosts behind
/// it. It re-reads the queue when a host changes, goes on by itself when a question is answered
/// or a goal snoozed, and saves a Done that waits for its undo before the app quits.
@MainActor final class InboxController: ObservableObject {
    @Published private(set) var session: InboxSession?
    var active: Bool { session != nil }
    var current: InboxItem? { session?.current }
    /// Opens and records the new item (or the empty queue) in this window.
    var openCurrent: (() -> Void)?
    /// A goal made beside an item (#398), which the block under the card names while that item is current.
    struct Created: Equatable { let goalID: String, title: String, side: Bool, itemID: String }
    @Published var created: Created?
    /// ⌘1 puts the keyboard in the card's list of reviews (#389).
    @Published private(set) var listFocusRequest = 0
    /// ⌘1 puts the keyboard in the card's list of the goal's requests (#399).
    @Published private(set) var rowsFocusRequest = 0
    /// ⌘1 puts the keyboard on the answers of a request alone on its card (#400).
    @Published private(set) var choicesFocusRequest = 0
    /// False when the card has no list, nor answers to choose.
    func focusList() -> Bool {
        guard !isPaused else { return false }
        if (session?.rows.count ?? 0) > 1 { rowsFocusRequest += 1; return true }
        if current?.hasSeveralReviews == true { listFocusRequest += 1; return true }
        guard current.flatMap(choices) != nil, session?.currentOutcome == nil else { return false }
        choicesFocusRequest += 1
        return true
    }
    /// The fixed answers of an item's request (#400).
    func choices(_ item: InboxItem) -> ActionChoices? {
        guard case .action(let goalID, let action) = item.kind else { return nil }
        return view(item)?.goal(goalID)?.choices(for: action)
    }
    /// The denied call an item's request is about (#477).
    func deniedCall(_ item: InboxItem) -> DeniedCallRequest? {
        guard case .action(let goalID, let action) = item.kind, let view = view(item) else { return nil }
        return view.goal(goalID).flatMap { view.deniedCallRequest($0, action) }
    }
    /// Sends an answer to the current request and goes on.
    @discardableResult func answer(_ reply: String, for item: InboxItem) -> Bool {
        guard current?.id == item.id else { return false }
        var answered = false
        move { answered = $0.answer(reply); return answered }
        return answered
    }
    /// 1–9 with the keyboard on the card sends the corresponding single-choice answer.
    @discardableResult func answer(number: Int) -> Bool {
        guard let item = current, session?.currentOutcome == nil, !isAway, let choices = choices(item),
              !choices.allowsSeveral, (1...9).contains(number),
              choices.options.indices.contains(number - 1) else { return false }
        return answer(choices.options[number - 1], for: item)
    }
    /// The goal's requests the card lists (#399).
    var rows: [InboxSession.Row] { session?.rows ?? [] }
    /// The card lists more than one request of the goal.
    var isGrouped: Bool { rows.count > 1 }
    /// Chooses another of the goal's requests; the page follows it.
    func choose(_ item: InboxItem) { move { $0.choose(item) } }
    private weak var local: Coordinator?
    /// The global session the window left (#398), kept while the user tries a narrower queue.
    private var leftGlobal: InboxSession?
    private var watching: [AnyCancellable] = []
    private var refreshQueued = false
    private var advance: DispatchWorkItem?

    private static var controllers: [Weak<InboxController>] = []
    init() { Self.controllers.removeAll { $0.value == nil }; Self.controllers.append(Weak(self)) }
    /// Saves every window's waiting Done (the app is quitting, or another window closes).
    static func flushAll() { for controller in controllers.compactMap(\.value) { controller.session?.flush() } }

    // MARK: Entering and leaving

    func enter(local: Coordinator, scope: InboxSession.Scope? = nil) {
        guard session == nil else { return }
        self.local = local
        let kept = scope == nil ? leftGlobal : nil
        if scope == nil { leftGlobal = nil }
        let session = kept ?? InboxSession(host: hostHooks(local), scope: scope)
        session.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &watching)
        session.$notice.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self, weak session] _ in session.map { self?.tell($0) } }.store(in: &watching)
        // A host's change fires before its state changes, so the queue is read in the next turn.
        local.changes.sink { [weak self] in self?.refreshSoon() }.store(in: &watching)
        RemoteHosts.shared.objectWillChange.sink { [weak self] in self?.watchRemotes(); self?.refreshSoon() }.store(in: &watching)
        self.session = session
        watchRemotes()
        // Where the user left off (#398): what changed meanwhile is read first.
        if let kept { kept.reenter() }
        openCurrent?()
    }
    func exit() {
        guard let session else { return }
        advance?.cancel(); advance = nil
        session.exit()
        tell(session)
        if session.scope == nil { leftGlobal = session }
        self.session = nil
        watching = []; remoteWatch = []
        local = nil
    }

    /// Forgets where the user left off and starts the queue from the top, as a new visit would.
    func startOver() {
        guard let local, let session else { return }
        let scope = session.scope
        exit()
        if scope == nil { leftGlobal = nil }
        enter(local: local, scope: scope)
    }

    /// Shows the session's notice (a Done that wasn't saved) as the window shows errors, whether
    /// the card or the bar is up, and also after leaving Inbox mode.
    private func tell(_ session: InboxSession) {
        guard let notice = session.notice else { return }
        session.notice = nil
        local?.ui.errorMessage = notice
    }

    private var remoteWatch: [AnyCancellable] = []
    private func watchRemotes() {
        remoteWatch = RemoteHosts.shared.hosts.map { host in host.changes.sink { [weak self] in self?.refreshSoon() } }
    }
    private func refreshSoon() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.refreshQueued = false
            self.refresh()
        }
    }
    private func refresh() {
        session?.refresh()
        goOnIfAnswered()
    }

    // MARK: Acting

    func next() { if !resume() { move { $0.next() } } }
    /// Back to what was in front of the user before (⇧⌘K).
    func previous() { if !resume() { move { $0.previous() } } }
    /// The page shows something else than the current item (#388): nothing acts on the item.
    var isAway: Bool { session?.isAway ?? false }
    var isPaused: Bool { session?.isPaused ?? false }
    /// Back to the item that was paused, as it was. False when none is.
    @discardableResult func resume() -> Bool {
        guard isPaused else { return false }
        openCurrent?()
        return true
    }
    /// Takes the user to what a goal's notification is about. False when nothing there needs them
    /// (the goal is only opened), or it's in front of them already.
    func follow(goalID: String, entry: GoalLedgerEntry?, view: WorkspaceView) -> Bool {
        guard let session else { return false }
        let before = session.current?.id, showing = !session.isAway
        guard session.follow(goalID: goalID, match: { items in entry.flatMap { view.inboxItem(notifiedBy: $0, goalID: goalID, among: items) } }) else { return false }
        if session.current?.id == before, showing { return false }
        advance?.cancel(); advance = nil
        openCurrent?()
        return true
    }
    /// Handles the page's own request instead of the paused item.
    func handlePageItem() {
        guard let session, let item = session.pageItem, session.follow(item) else { return }
        advance?.cancel(); advance = nil
        openCurrent?()
    }
    var canGoBack: Bool { session?.canGoBack ?? false }
    func canRevisit(_ item: InboxItem) -> Bool { session?.canRevisit(item) ?? false }

    /// The page belongs to workspace history, so the view restores it alongside this card.
    func revisit(_ item: InboxItem?, forward: Bool) {
        advance?.cancel(); advance = nil
        session?.revisit(item, forward: forward)
    }
    @discardableResult func done() -> Bool {
        guard let session, session.current != nil, !offersAllow else { return false }
        var done = false
        move { done = $0.done(); return done }
        return done
    }
    @discardableResult func snooze(goalID: String, on host: any WorkspaceHost, until: Date) -> Bool {
        guard let item = current, item.goalID == goalID, self.host(item) === host, !isAway else { return false }
        let local = self.local
        let descendants = host.view.goalDescendants(goalID).map(\.id)
        var started = false
        move { session in
            started = session.snooze(item, descendantGoalIDs: descendants, save: { complete in
                if let remote = host as? RemoteHost { remote.snoozeInboxGoal(goalID, until: until, completion: complete) }
                else {
                    complete(Result {
                        guard GoalActions.goal(host, goalID)?.status == "active" else {
                            throw YmuxError.message("The goal is no longer open")
                        }
                        try host.setGoalStatus(goalID, status: "snoozed", until: until)
                    })
                }
            }, reportFailure: { [weak local] in local?.ui.errorMessage = $0 })
            return started
        }
        return started
    }

    func undo() { move { $0.undo() } }
    /// A Done can complete the current item (or approve the review on the page).
    var canDone: Bool { session?.canDone == true && !offersAllow }
    /// The current request has buttons that allow a denied call. Done allows nothing, so it isn't beside them.
    private var offersAllow: Bool { current.flatMap(deniedCall)?.text != nil }
    /// The window's page changed.
    func show(_ page: InboxSession.Page) { session?.show(page) }
    /// An item in a few words, for a line that names it.
    func title(_ item: InboxItem) -> String {
        guard let view = view(item) else { return "an item" }
        switch item.kind {
        case .action(_, let action), .reviews(_, let action): return GoalMentionHosts.shared.plain(action, on: host(item))
        case .review(_, let guide, let request): return view.reviewGuide(guide)?.name ?? request.map { GoalMentionHosts.shared.plain($0, on: host(item)) } ?? "a review"
        case .attention(let session, _):
            // Once it's answered it's gone, and with it which of the two it was.
            let kind = agentRequest(item).map { $0.title == "Approval needed" ? "Approval for " : "Question from " } ?? "Request from "
            return kind + (view.session(session).map { view.agentName($0) } ?? "an agent")
        case .localTask(let goalID, let id): return view.goal(goalID)?.localTasks?.first { $0.id == id }?.title ?? "a local task"
        case .problem(let goalID, let key): return view.goal(goalID)?.backgroundProblems?.first { $0.key == key }?.reason ?? "a background problem"
        }
    }
    /// The agent's request an item is about, while it's open.
    func agentRequest(_ item: InboxItem) -> Attention? {
        guard case .attention(_, let id) = item.kind else { return nil }
        return view(item)?.attention.first { $0.id == id }
    }
    /// The review an approval is for.
    func reviewName(_ done: InboxSession.PendingDone) -> String? { done.guideID.flatMap { view(done.item)?.reviewGuide($0)?.name } }
    private func move(_ act: (InboxSession) -> Bool) {
        guard let session else { return }
        let before = session.current?.id, wasOver = session.currentOutcome != nil
        advance?.cancel(); advance = nil
        _ = act(session)
        // Also when Undo opens again what the user had gone back to.
        if session.current?.id != before || (wasOver && session.currentOutcome == nil) { openCurrent?() }
    }
    /// What the user finished (a question answered, a goal snoozed or marked done, a request done
    /// from its goal's page) leaves by itself, a moment later so they see it (`currentIsFinished`).
    private func goOnIfAnswered() {
        guard let session, let item = session.current, let outcome = session.currentOutcome, session.currentIsFinished, !session.isAway, advance == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.advance = nil
            guard self.session?.current?.id == item.id, self.session?.currentOutcome == outcome, self.session?.currentIsFinished == true else { return }
            self.move { $0.goOn() }
        }
        advance = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    // MARK: Hosts

    /// The host an item is on; its data is this Mac's when it has no host.
    func host(_ item: InboxItem) -> (any WorkspaceHost)? {
        guard let id = item.hostID else { return local }
        return RemoteHosts.shared.host(id: id)
    }
    private func view(_ item: InboxItem) -> WorkspaceView? { host(item)?.view }

    /// Questions carry a session ID; look up its goal on the item's host.
    func goalID(for item: InboxItem) -> String? {
        if case .attention(let session, _) = item.kind { return view(item)?.pageGoalID(ofSession: session) }
        return item.goalID
    }

    private func justClosedHere(_ item: InboxItem) -> Bool {
        guard let remote = host(item) as? RemoteHost, let id = item.goalID ?? { if case .attention(let session, _) = item.kind { return remote.view.pageGoalID(ofSession: session) }; return nil }() else { return false }
        return remote.wasJustClosedHere(id)
    }

    private func hostHooks(_ local: Coordinator) -> InboxSession.Host {
        InboxSession.Host(
            items: { [weak local] in
                guard let local else { return [] }
                return RemoteHosts.shared.inboxItems(local: local)
            },
            isOpen: { [weak self] item, action in self?.view(item)?.inboxActionIsOpen(item, action: action) ?? false },
            outcome: { [weak self] item, baseline in
                let outcome = self?.view(item)?.inboxOutcome(item, baseline: baseline) ?? .closed
                return outcome == .closed && self?.justClosedHere(item) == true ? .goalDone : outcome
            },
            humanEntry: { [weak self] item in self?.view(item)?.inboxHumanEntry(item) },
            userEnded: { [weak self] item, baseline in (self?.view(item)?.inboxUserEnded(item, baseline: baseline) ?? false) || self?.justClosedHere(item) == true },
            held: { [weak self] item, baseline in self?.view(item)?.inboxHeldReview(item, baseline: baseline) },
            reviewMark: { [weak self] item, guide in self?.view(item)?.inboxReviewMark(item, guideID: guide) },
            reviewIsDone: { [weak self] item, guide in self?.view(item)?.inboxReviewIsDone(item, guideID: guide) ?? false },
            edited: { [weak self] item in self?.view(item)?.inboxEditedAction(item) },
            complete: { [weak self] done in
                guard let self, let host = self.host(done.item) else { throw YmuxError.message("This goal's host isn't available") }
                try host.completeHumanAction(done.goalID, action: done.action, now: Date(), requestID: done.requestID)
            },
            answer: { [weak self] item, reply, requestID in
                guard let host = self?.host(item), case .action(let goalID, let action) = item.kind else {
                    throw YmuxError.message("This goal's host isn't available")
                }
                try host.answerHumanAction(goalID, action: action, text: reply, requestID: requestID)
            },
            isSending: { [weak self] item, requestID in
                guard let remote = self?.host(item) as? RemoteHost else { return false }
                return remote.queue.contains { $0.requestID == requestID }
            },
            isAvailable: { [weak self] item in self?.view(item)?.inboxItemIsHere(item) ?? false },
            isGoalDone: { [weak self] item in self?.view(item)?.inboxGoalIsDone(item) ?? false },
            pageGoal: { [weak self] item in self?.goalID(for: item) },
            schedule: { delay, body in
                let work = DispatchWorkItem { MainActor.assumeIsolated { body() } }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                return { work.cancel() }
            })
    }
}

extension RemoteHosts {
    func inboxScopes(local: Coordinator) -> [InboxSession.Scope] {
        MergedSidebar.inboxScopes(sidebarHosts(local: local.projection),
                                  remoteNames: Dictionary(hosts.map { ($0.config.id, $0.config.name) }, uniquingKeysWith: { first, _ in first }))
    }

    /// Inbox mode's queue (#376): this Mac's and every remote host's items, in ⇧⌘J's order.
    func inboxItems(local: Coordinator) -> [InboxItem] {
        InboxQueue.items(local: local.view, remotes: hosts.map { HostNavigation.Remote(hostID: $0.config.id, name: $0.config.name, view: $0.view) },
                         rows: needsYouRows(local: local.projection))
    }
}
