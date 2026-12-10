import AppKit
import UserNotifications
import YmuxCore

/// Posts macOS notifications for goal updates and requests from all hosts.
@MainActor final class GoalNotifier: NSObject, UNUserNotificationCenterDelegate {
    private weak var model: (any WorkspaceHost)?
    /// The active workspace window and its commands.
    private var workspace: () -> (WorkspaceCommands?, NSWindow?)
    private var requested = false
    /// Notification Center needs a real app bundle; `swift run` builds have none.
    private let center: UNUserNotificationCenter? = Bundle.main.bundleIdentifier == nil || AppVersion.channel == "unpackaged" ? nil : .current()

    init(model: any WorkspaceHost, workspace: @escaping () -> (WorkspaceCommands?, NSWindow?)) {
        self.model = model; self.workspace = workspace
        super.init()
        center?.delegate = self
        add(model)
        requestAuthorizationIfEnabled()
        // What the user is looking at changes with the app, the key window and navigation (#200).
        let events = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification] {
            observers.append(events.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshViewedGoal() }
            })
        }
        refreshViewedGoal()
    }

    private var observers: [NSObjectProtocol] = []
    private var refreshQueued = false
    /// Tells the coordinator which goal's discussion is in front of the user, once the
    /// current change has settled: the active window and a goal's tab can each change
    /// a moment after the event that started the change.
    func refreshViewedGoal() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshQueued = false
                let shown = self.shownGoalID
                let review = self.shownReview
                // Each host hears only of its own goals and reviews.
                for host in ([self.model].compactMap { $0 } + self.hosts) {
                    let has = { (id: String?) in id.flatMap { id in host.view.state.goals?.contains { $0.id == id } == true ? id : nil } }
                    let hasReview = review.flatMap { review in host.view.reviewGuide(review.guide)?.goalID == review.goal ? review.guide : nil }
                    if host.ui.viewedGoalID != has(shown) { host.ui.viewedGoalID = has(shown) }
                    if host.ui.viewedReviewGuideID != hasReview { host.ui.viewedReviewGuideID = hasReview }
                }
            }
        }
    }

    /// Asks once per launch, while notifications are on; macOS shows its prompt only the first time.
    func requestAuthorizationIfEnabled() {
        guard let center, !requested, model?.view.state.settings.notifiesAgentPosts == true else { return }
        requested = true
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Notifies of agents' posts on another host too (a remote host, step 6b).
    func add(_ host: any WorkspaceHost) {
        _ = host.addClientListener(client: "") { event in
            guard case .reviewsDeleted(let ids) = event else { return }
            ReviewMemory.shared.remove(ids)
            NotificationCenter.default.post(name: .reviewsDeleted, object: ids)
        }
        _ = host.addAgentPostListener { [weak self, weak host] goal, entry in
            // A trusted goal's request that started here by itself isn't a request for the user (#362).
            if let remote = host as? RemoteHost, RemoteHosts.shared.localTasks?.startedAutomatically(goal: goal, entry: entry, host: remote.config.id) == true { return }
            self?.post(goal: goal, entry: entry, background: host?.view.goalRunsInBackground(goal) ?? false)
        }
        if host !== model { hosts.append(host) }
    }
    /// The remote hosts whose posts this notifies of; `viewedGoalID` is kept on each.
    private var hosts: [any WorkspaceHost] = []

    private func post(goal: Goal, entry: GoalLedgerEntry, background: Bool) {
        requestAuthorizationIfEnabled()
        guard let center, let settings = model?.view.state.settings, settings.notifiesAgentPosts, !isShowing(goal.id),
              let note = GoalNotification(goal: goal, entry: entry, background: background, onlyRequests: settings.notifiesOnlyRequests) else { return }
        let content = UNMutableNotificationContent()
        content.title = note.title; content.body = note.body
        content.sound = .default; content.threadIdentifier = note.goalID
        content.userInfo = ["goalID": note.goalID, "entryID": note.entryID]
        center.add(UNNotificationRequest(identifier: note.entryID, content: content, trigger: nil))
    }

    /// The user is already reading this goal's discussion.
    private func isShowing(_ goalID: String) -> Bool { shownGoalID == goalID }

    /// The goal whose discussion is in the key window of the active app.
    private var shownGoalID: String? {
        let (commands, window) = workspace()
        return NSApp.isActive && window?.isKeyWindow == true && commands?.tab == .discussion ? commands?.goalID : nil
    }
    /// The review in the key window of the active app (#309).
    private var shownReview: (goal: String, guide: String)? {
        let (commands, window) = workspace()
        return NSApp.isActive && window?.isKeyWindow == true ? commands?.review : nil
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let goalID = response.notification.request.content.userInfo["goalID"] as? String else { return }
        // Notifications posted by older versions have no entry.
        let entryID = response.notification.request.content.userInfo["entryID"] as? String
        await MainActor.run { open(goalID, entryID: entryID) }
    }

    private func open(_ goalID: String, entryID: String?) {
        guard ([model].compactMap { $0 } + hosts).contains(where: { $0.view.state.goals?.contains { $0.id == goalID } == true }) else { return }
        let (commands, window) = workspace()
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        commands?.send(.openNotification(goalID: goalID, entryID: entryID))
    }
}
