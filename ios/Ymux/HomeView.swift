import SwiftUI
import YmuxProtocol

/// The phone's own order (#261; the owner chose it over the Mac sidebar's on 2026-11-08).
/// A phone shows a few rows at a time, so what changed lately comes first, rather than the
/// order the user arranged on the Mac:
/// - "Needs you" (`requests`), in its own tab since #266: each open action and each agent waiting for input.
/// - The Mac's sidebar groups (#373), in the Mac's order, each with the goals the Mac shows in
///   it, so they stay in view whatever happens elsewhere; empty ones are left out. With an
///   older Mac, Starred instead: the goals the user starred.
/// - Recent: every other open goal, unread ones first, then by latest activity.
/// - Background (#279): goals that run in the background, as the Mac's sidebar lists them
///   (`inBackground`): from a Mac with #295 also while they work, until they need the user or
///   have a problem. Its header says how many work ("· 2 running"). Closed until opened.
/// - Closed runs (#295): background runs their lead closed with nothing for the user, which the
///   Mac lists under Background instead of Done. Closed until opened.
/// - Snoozed and Done, closed until opened, as on the Mac.
/// A subgoal is a row of its own, sorted by its own activity, with its parent's title under
/// it: nesting would either hide a busy subgoal under a quiet parent or pull the parent up
/// with it. Ties keep the Mac's order, so the list doesn't shuffle.
struct GoalGroups {
    struct Row: Identifiable, Equatable { let goal: HostAPI.GoalSummary; let parentTitle: String?; var id: String { goal.id } }
    struct Section: Identifiable, Equatable {
        let title: String; let rows: [Row]
        /// Background's goals at work (#295), counted as the Mac's header counts them.
        var running = 0
        /// One of the Mac's groups (#373), by ID: its name may be any title.
        var groupID: String? = nil
        var id: String { groupID.map { "group:" + $0 } ?? title }
    }
    /// One thing waiting on the user: an open action, or an agent asking for input.
    struct Request: Identifiable, Equatable {
        let goal: HostAPI.GoalSummary
        let text: String
        let isAction: Bool
        var approval: HostAPI.PendingApproval?
        var id: String { approval.map { "card:" + $0.id } ?? (goal.id + "\u{1F}" + text) }
    }

    /// The sections that stay closed until the user opens them, as on the Mac.
    static let collapsedByDefault: Set<String> = ["Background", "Closed runs", "Snoozed", "Done"]

    /// The newest discussion entry's time (a post, a reply, a recorded status change);
    /// an older Mac doesn't send it, so its last change then.
    static func activity(_ goal: HostAPI.GoalSummary) -> Date { goal.lastActivityAt ?? goal.updatedAt }
    static func newerFirst(_ a: HostAPI.GoalSummary, _ b: HostAPI.GoalSummary) -> Bool {
        let x = activity(a), y = activity(b)
        return x != y ? x > y : a.order < b.order
    }
    static func unreadThenNewer(_ a: HostAPI.GoalSummary, _ b: HostAPI.GoalSummary) -> Bool {
        a.unseen != b.unseen ? a.unseen : newerFirst(a, b)
    }

    /// `groups`: the Mac's groups (#373); nil from an older Mac, which has Starred instead.
    static func sections(_ goals: [HostAPI.GoalSummary], groups: [HostAPI.GoalGroupInfo]? = nil) -> [Section] {
        let titles = Dictionary(goals.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        func rows(_ list: [HostAPI.GoalSummary]) -> [Row] { list.map { Row(goal: $0, parentTitle: $0.parentID.flatMap { titles[$0] }) } }
        let open = goals.filter { $0.status != "done" }
        let current = open.filter { $0.viewStatus != "snoozed" && $0.inBackground != true }
        let background = open.filter { $0.viewStatus != "snoozed" && $0.inBackground == true }
        let finished = goals.filter { $0.status == "done" }.sorted { ($0.finishedAt ?? $0.updatedAt) > ($1.finishedAt ?? $1.updatedAt) }
        let done = finished.filter { $0.closedInBackground != true }, closedRuns = finished.filter { $0.closedInBackground == true }
        // Top-level goals only: a subgoal's agents count toward its parent, as on the Mac.
        let inBackground = Set(background.map(\.id))
        let running = background.filter { $0.busy == true && $0.parentID.map { !inBackground.contains($0) } ?? true }.count
        // The Mac's groups, or Starred from an older Mac. Rows keep the phone's own order (#261).
        let grouped: [Section], inGroup: (HostAPI.GoalSummary) -> Bool
        if let groups {
            grouped = groups.map { group in Section(title: group.name, rows: rows(current.filter { $0.groupID == group.id }.sorted(by: unreadThenNewer)), groupID: group.id) }
            let known = Set(groups.map(\.id))
            inGroup = { $0.groupID.map(known.contains) ?? false }
        } else {
            grouped = [Section(title: "Starred", rows: rows(current.filter(\.starred).sorted(by: unreadThenNewer)))]
            inGroup = \.starred
        }
        return (grouped + [
            Section(title: "Recent", rows: rows(current.filter { !inGroup($0) }.sorted(by: unreadThenNewer))),
            Section(title: "Background", rows: rows(background.sorted(by: newerFirst)), running: running),
            Section(title: "Closed runs", rows: rows(closedRuns)),
            Section(title: "Snoozed", rows: rows(open.filter { $0.viewStatus == "snoozed" }.sorted(by: newerFirst))),
            Section(title: "Done", rows: rows(done)),
        ]).filter { !$0.rows.isEmpty }
    }

    static func requests(_ goals: [HostAPI.GoalSummary]) -> [Request] {
        goals.sorted(by: newerFirst).flatMap { requests(for: $0) }
    }

    static func requests(for goal: HostAPI.GoalSummary) -> [Request] {
        guard goal.status != "done", goal.viewStatus != "snoozed" else { return [] }
        var items = goal.humanActions.map { Request(goal: goal, text: $0, isAction: true) }
        if goal.cards.isEmpty, let lead = goal.lead, lead.phase == "needsYou" {
            items.append(Request(goal: goal, text: "\(lead.title) is waiting for your input", isAction: false))
        }
        items += goal.cards.map { Request(goal: goal, text: $0.title, isAction: false, approval: $0) }
        return items
    }
}

extension HostAPI.GoalSummary {
    var cards: [HostAPI.PendingApproval] { (pendingApprovals ?? []) + (pendingRequests ?? []) }
}

/// The home screen's tabs (#266): the goal manager (#280, first, when the Mac has it), what
/// needs the user, the goals, and the scheduled goals, switched at the bottom. The tab the
/// user left is where the app opens next time; a new install opens on the goal manager.
enum HomeTab: String {
    case manager, quickChat, needsYou, goals, scheduled
    static let storageKey = "homeTab"
    /// The tab to show: the stored one, unless the Mac can't show the goal manager.
    static func shown(_ stored: String, managerAvailable: Bool, quickChatAvailable: Bool = false) -> String {
        if stored == quickChat.rawValue && !quickChatAvailable { return managerAvailable ? manager.rawValue : needsYou.rawValue }
        return stored == manager.rawValue && !managerAvailable ? needsYou.rawValue : stored
    }
}

struct HomeView: View {
    let model: AppModel
    @AppStorage(HomeTab.storageKey) private var tab = HomeTab.manager.rawValue

    var body: some View {
        let requests = GoalGroups.requests(model.goals)
        // An older Mac (or one not reached yet) has no goal manager tab.
        let managerAvailable = model.supports(.managerDiscussion)
        let quickAvailable = model.supports(.quickChat)
        let conversations = (managerAvailable ? model.managers : []) + (quickAvailable ? model.quickChats : [])
        let managers = conversations.filter { $0.pendingRequests?.isEmpty == false }
        TabView(selection: Binding(get: { HomeTab.shown(tab, managerAvailable: managerAvailable, quickChatAvailable: quickAvailable) }, set: { tab = $0 })) {
            if managerAvailable {
                ManagerView(model: model)
                    .tabItem { Label("Manager", systemImage: "sparkles") }
                    .tag(HomeTab.manager.rawValue)
            }
            if quickAvailable {
                ManagerView(model: model, quick: true)
                    .tabItem { Label("Quick chat", systemImage: "bubble.left.and.text.bubble.right") }
                    .badge(model.quickChats.filter { $0.unseenAt != nil }.count)
                    .tag(HomeTab.quickChat.rawValue)
            }
            NeedsYouView(model: model, requests: requests, managers: managers)
                .tabItem { Label("Needs you", systemImage: "hand.raised") }
                .badge(requests.count + managers.reduce(0) { $0 + ($1.pendingRequests?.count ?? 0) })
                .tag(HomeTab.needsYou.rawValue)
            GoalsView(model: model)
                .tabItem { Label("Goals", systemImage: "list.bullet") }
                .tag(HomeTab.goals.rawValue)
            ScheduledGoalsView(model: model)
                .tabItem { Label("Scheduled", systemImage: "calendar.badge.clock") }
                .badge(model.triggers?.pendingCount ?? 0)
                .tag(HomeTab.scheduled.rawValue)
        }
        .onChange(of: model.goalRequest, initial: true) { _, goal in if goal != nil { tab = HomeTab.goals.rawValue } }
        .onChange(of: model.quickChatRequest) { tab = HomeTab.quickChat.rawValue }
        .onChange(of: model.managerRequest) { tab = HomeTab.manager.rawValue }
        .onChange(of: model.triggerRequest) { _, request in if request != nil { tab = HomeTab.scheduled.rawValue } }
        .task(id: model.connection == .connected) { await model.loadTriggers() }
    }
}

/// What a tab's top bar shows on the leading side: the connection icon, and New goal.
private struct HomeToolbar: ToolbarContent {
    let model: AppModel
    @Binding var newGoal: Bool
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { ConnectionButton(model: model) }
        ToolbarItem(placement: .primaryAction) {
            Button { newGoal = true } label: { Label("New goal", systemImage: "square.and.pencil") }.accessibilityIdentifier("newGoal")
        }
    }
}

/// Each open action, and each agent waiting for input, newest goal first.
struct NeedsYouView: View {
    let model: AppModel
    let requests: [GoalGroups.Request]
    let managers: [HostAPI.ManagerState]
    @State private var navigationError: String?
    @State private var newGoal = false
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if model.showsDiagnostics { Text(model.diagnostics).font(.caption2).accessibilityIdentifier("diagnostics") }
                ForEach(managers, id: \.sessionID) { manager in
                    ForEach(manager.pendingRequests ?? []) { card in
                        inboxCard(card, title: (manager.projectID == nil ? "Goal manager" : "Quick chat") + (manager.description.map { " · " + $0 } ?? ""), icon: manager.projectID == nil ? "sparkles" : "bubble.left") {
                            Task {
                                do { try await model.openManager(manager.sessionID) }
                                catch { navigationError = error.localizedDescription }
                            }
                        }
                    }
                }
                ForEach(requests) { request in
                    if let card = request.approval {
                        inboxCard(card, title: request.goal.title, icon: "target") { path.append(request.goal.id) }
                    } else {
                        NavigationLink(value: request.goal.id) {
                            VStack(alignment: .leading, spacing: 3) {
                                MentionText(request.text).font(.body)
                                // Some requests can't be answered yet; this says whether the goal is still being worked on (#293).
                                (Text(request.goal.title) + (GoalStatus.agentWorking(request.goal) ? Text(" · ") + GoalStatus.workingText : Text("")))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        // Its fixed answers (#400), right under it: a tap answers without opening the goal.
                        if request.isAction, let choices = model.choices(request.goal, request.text) {
                            ChoiceButtons(model: model, goalID: request.goal.id, action: request.text, choices: choices, compact: true)
                                .listRowSeparator(.hidden, edges: .top)
                                .accessibilityIdentifier("choices-" + request.text)
                        }
                    }
                }
            }
            .overlay {
                if requests.isEmpty && managers.isEmpty {
                    if model.goals.isEmpty, model.connection != .connected {
                        ContentUnavailableView("Not reachable yet", systemImage: "desktopcomputer", description: Text("Goals appear here once ymux on your Mac is reachable."))
                    } else {
                        ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle", description: Text("Requests from your goals and agents waiting for your input show here."))
                    }
                }
            }
            .alert("Couldn’t open conversation", isPresented: Binding(get: { navigationError != nil }, set: { if !$0 { navigationError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(navigationError ?? "") }
            .navigationTitle("Needs you")
            .navigationDestination(for: String.self) { GoalView(model: model, goalID: $0).toolbar(.hidden, for: .tabBar) }
            .refreshable { await model.refresh() }
            .toolbar { HomeToolbar(model: model, newGoal: $newGoal) }
            .sheet(isPresented: $newGoal) { NewGoalView(model: model) }
        }
        .opensGoals(model) { if path.last != $0 { path.append($0) } }
    }

    private func inboxCard(_ card: HostAPI.PendingApproval, title: String, icon: String, open: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: open) {
                HStack {
                    Label(title, systemImage: icon).multilineTextAlignment(.leading)
                    Spacer()
                    Image(systemName: "chevron.right")
                }.font(.subheadline.weight(.medium)).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).accessibilityIdentifier("open-" + card.id)
            PhoneApprovalCard(model: model, approval: card)
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
    }
}

struct GoalsView: View {
    let model: AppModel
    @State private var newGoal = false
    @State private var path: [String] = []
    /// Sections the user opened or closed, kept across launches; the rest follow `collapsedByDefault`.
    @AppStorage("toggledSections") private var toggledSections = ""
    private func expanded(_ title: String) -> Bool {
        GoalGroups.collapsedByDefault.contains(title) == toggledSections.split(separator: "\n").contains { $0 == title }
    }
    /// A Mac group's section (#373) starts open; it's remembered by its ID, so a renamed group stays as it was.
    private func expanded(_ section: GoalGroups.Section) -> Bool { section.groupID == nil ? expanded(section.title) : !toggledSections.split(separator: "\n").contains { $0 == section.id } }
    private func toggle(_ title: String) {
        var toggled = Set(toggledSections.split(separator: "\n").map(String.init))
        if toggled.remove(title) == nil { toggled.insert(title) }
        toggledSections = toggled.sorted().joined(separator: "\n")
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if model.showsDiagnostics { Text(model.diagnostics).font(.caption2).accessibilityIdentifier("diagnostics") }
                let creating = model.queue.compactMap { if case .create(let g) = $0 { g } else { nil } }
                if !creating.isEmpty {
                    Section("Waiting to send") { ForEach(creating, id: \.requestID) { Label($0.title, systemImage: "clock") } }
                }
                ForEach(GoalGroups.sections(model.goals, groups: model.groups)) { section in
                    let title = section.title
                    // Collapsible: the sections closed until opened, and the Mac's groups (#373).
                    if GoalGroups.collapsedByDefault.contains(section.title) || section.groupID != nil {
                        let open = expanded(section)
                        Section {
                            if open { rows(section) }
                        } header: {
                            Button { withAnimation { toggle(section.groupID == nil ? section.title : section.id) } } label: {
                                HStack(spacing: 6) {
                                    Text(title); Text(String(section.rows.count)).foregroundStyle(.tertiary)
                                    if section.running > 0 {
                                        // Background's goals at work (#295), with the ring rows use for an agent working.
                                        (Text("· ").foregroundColor(.secondary) + Text(Image(systemName: "circle")).fontWeight(.heavy) + Text(" \(section.running) running"))
                                            .foregroundStyle(.green)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0)).font(.caption.bold())
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("\(title), \(section.rows.count) \(section.rows.count == 1 ? "goal" : "goals")" + (section.running > 0 ? ", \(section.running) running" : ""))
                            .accessibilityValue(open ? "Shown" : "Hidden")
                            .accessibilityIdentifier(section.groupID == nil ? "section-" + section.title : "group-" + section.title)
                        }
                    } else {
                        Section(title) { rows(section) }
                    }
                }
                if model.goals.isEmpty, model.connection != .connected {
                    Text("Goals appear here once ymux on your Mac is reachable.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Goals")
            .navigationDestination(for: String.self) { GoalView(model: model, goalID: $0).toolbar(.hidden, for: .tabBar) }
            .refreshable { await model.refresh() }
            .toolbar { HomeToolbar(model: model, newGoal: $newGoal) }
            .sheet(isPresented: $newGoal) { NewGoalView(model: model) }
        }
        .opensGoals(model) { if path.last != $0 { path.append($0) } }
        .onChange(of: model.goalRequest, initial: true) { _, goal in
            guard let goal else { return }
            if path.last != goal { path.append(goal) }
            model.goalRequest = nil
        }
    }

    private func rows(_ section: GoalGroups.Section) -> some View {
        ForEach(section.rows) { row in
            NavigationLink(value: row.goal.id) { GoalRow(goal: row.goal, parentTitle: row.parentTitle) }
                .accessibilityIdentifier("goal-" + row.goal.title)
        }
    }
}

/// The connection in words and in the icon's badge: "Connected to <Mac>", or how old the cache is.
struct ConnectionStatus: Equatable {
    enum Tone { case connected, connecting, offline, unpaired }
    let tone: Tone
    let text: String
    /// Why the app couldn't connect, for each address it tried.
    let detail: String?

    static func of(_ connection: AppModel.Connection, hostName: String?, updatedAt: Date?, now: Date = .now, restarting: Bool = false) -> ConnectionStatus {
        let mac = hostName ?? "your Mac"
        // While ymux restarts, being offline is expected: it's on its way back (#289).
        if restarting, connection != .unpaired { return ConnectionStatus(tone: .connecting, text: "Restarting ymux on \(mac)…", detail: nil) }
        switch connection {
        case .connected: return ConnectionStatus(tone: .connected, text: "Connected to \(mac)", detail: nil)
        case .connecting: return ConnectionStatus(tone: .connecting, text: "Connecting to \(mac)…", detail: nil)
        case .unpaired: return ConnectionStatus(tone: .unpaired, text: "Not paired", detail: nil)
        case .offline(let reason):
            let formatter = RelativeDateTimeFormatter(); formatter.dateTimeStyle = .named
            let updated = updatedAt.map { " · updated " + formatter.localizedString(for: $0, relativeTo: now) } ?? ""
            return ConnectionStatus(tone: .offline, text: "Offline" + updated, detail: reason)
        }
    }
    /// The badge on the Mac icon, and its colour.
    var badge: (symbol: String, color: Color) {
        switch tone {
        case .connected: ("checkmark.circle.fill", .green)
        case .connecting: ("ellipsis.circle.fill", .gray)
        case .offline, .unpaired: ("xmark.circle.fill", .red)
        }
    }
}

/// The connection as an icon in the top bar (#266), instead of a line of text: the Mac with a
/// green tick, grey dots while connecting, or a red cross offline. VoiceOver reads the status;
/// a tap shows it in full, with why it can't connect, and Unpair.
struct ConnectionButton: View {
    let model: AppModel
    @State private var showing = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let status = ConnectionStatus.of(model.connection, hostName: model.hostName ?? model.pairing?.name, updatedAt: model.updatedAt, now: context.date, restarting: model.restart?.isRestarting == true)
            Button { showing = true } label: { ConnectionIcon(status: status) }
                .accessibilityLabel(status.text)
                .accessibilityValue(status.detail ?? "")
                .accessibilityHint("Shows the connection to your Mac")
                .accessibilityIdentifier("status")
        }
        .sheet(isPresented: $showing) { ConnectionSheet(model: model) }
    }
}

struct ConnectionIcon: View {
    let status: ConnectionStatus
    var body: some View {
        Image(systemName: "desktopcomputer")
            .foregroundStyle(.primary)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: status.badge.symbol)
                    .font(.system(size: 11, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, status.badge.color)
                    .background(Circle().fill(Color(.systemBackground)).padding(-1.5))
                    .offset(x: 5, y: 4)
            }
            .padding(.trailing, 3)
    }
}

/// The connection in full: the status, why it can't connect, the Mac's ymux and its
/// Restart (#289), and Unpair.
struct ConnectionSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let status = ConnectionStatus.of(model.connection, hostName: model.hostName ?? model.pairing?.name, updatedAt: model.updatedAt, now: context.date, restarting: model.restart?.isRestarting == true)
                List {
                    Section {
                        Label { Text(status.text) } icon: { ConnectionIcon(status: status) }
                            .accessibilityIdentifier("connectionStatus")
                        if let detail = status.detail { Text(detail).font(.callout).foregroundStyle(.orange) }
                    }
                    if case .offline = model.connection, model.restart?.isRestarting != true {
                        Section { Button("Try again") { Task { await model.refresh() } } }
                    }
                    if model.connection == .connected, model.supports(.usageLimits), let usage = model.usageLimits {
                        Section {
                            NavigationLink {
                                UsageLimitsView(model: model)
                            } label: {
                                LabeledContent {
                                    if usage.hasError { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                                    Text(usage.minimum.map { "\($0)% left" } ?? (usage.refreshing ? "Checking…" : "Unavailable"))
                                } label: {
                                    Label("Usage limits", systemImage: "gauge.with.dots.needle.50percent")
                                }
                            }.accessibilityIdentifier("usage-limits")
                        }
                    }
                    // Offline, Restart can't run: the sheet stays about the connection, unless a
                    // restart is under way or just failed.
                    if model.connection == .connected || model.restart != nil { RestartSection(model: model) }
                    Section {
                        Button("Unpair", role: .destructive) { model.unpair(); dismiss() }
                    } footer: {
                        if let name = model.hostName ?? model.pairing?.name { Text("Paired with \(name).") }
                    }
                }
            }
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents(model.usageLimits == nil ? [.medium, .large] : [.large])
    }
}

struct GoalRow: View {
    let goal: HostAPI.GoalSummary
    var parentTitle: String? = nil
    /// The goal's own requests: in a flat list, a parent doesn't repeat its subgoals' count.
    private var needsYou: Int { GoalGroups.requests(for: goal).count }
    var body: some View {
        HStack(spacing: 10) {
            PhaseDot(phase: goal.phase, running: GoalStatus.agentWorking(goal))
            VStack(alignment: .leading, spacing: 2) {
                Text(goal.title).font(.body).lineLimit(2)
                // One text, so it reads as one line and its parent's title isn't a second "row title".
                (Text(GoalStatus.title(goal))
                    + (parentTitle.map { Text(" · ") + Text(Image(systemName: "arrow.turn.left.up")) + Text(" " + $0) } ?? goal.projectName.map { Text(" · " + $0) } ?? Text(""))
                    + Text(" · ") + Text(GoalGroups.activity(goal), format: .relative(presentation: .named)))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            // A background goal shown outside Background, or done, says so (#279); one with a problem with a warning (#295).
            if goal.backgroundProblem != nil, goal.status != "done" {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).accessibilityLabel("Out of Background: " + (goal.backgroundProblem ?? ""))
            }
            if goal.background == true, goal.inBackground != true {
                Image(systemName: "rectangle.stack").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Runs in the background")
            }
            if needsYou > 0 {
                Text(String(needsYou)).font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2).background(.orange, in: Capsule()).foregroundStyle(.white)
            } else if goal.unseen, !(goal.background == true && (goal.inBackground == true || goal.status == "done")) {
                // A background goal waiting in Background or done shows no unread dot, as on the Mac (#279).
                Circle().fill(.blue).frame(width: 9, height: 9).accessibilityLabel("Unread")
            }
        }
    }
}

/// What the phone shows of a goal's status, as the Mac's sidebar does (#293): the color says
/// what the goal is waiting on (orange: you; green: an agent), and an agent at work on it or
/// its subgoals (`running`: a turn, a wait for its workers' reports, or background tasks) is
/// shown as well, also while it needs you. A request can wait until you're able to act on it,
/// so the lists show whether the goal is still being worked on meanwhile.
enum GoalStatus {
    /// A background goal's agents can be busy without a turn (work not yet handed to them, #295).
    static func agentWorking(_ goal: HostAPI.GoalSummary) -> Bool { (goal.running || goal.busy == true) && goal.status != "done" }
    /// The status in words: the Mac's goal page says "Needs you · Agent working" when both hold.
    static func title(_ goal: HostAPI.GoalSummary) -> String {
        goal.phase == "needsYou" && agentWorking(goal) ? "Needs you · " + working : goal.phaseTitle
    }
    static let working = "Agent working"
    /// "Agent working" after the ring the dots use for it.
    static var workingText: Text { Text(Image(systemName: "circle")).foregroundColor(.green).fontWeight(.heavy) + Text(" " + working) }
}

/// A goal's (or the goal manager's) status dot: its phase's color, with a green ring around it
/// while an agent works (#293), so a goal that needs you shows both. The ring stands clear of
/// the dot, so the two colors don't run together in light or dark mode.
struct PhaseDot: View {
    let phase: String; let running: Bool
    var body: some View {
        Circle().fill(color).frame(width: 10, height: 10)
            .overlay { if running { Circle().stroke(Color.green, lineWidth: 2).frame(width: 17, height: 17) } }
            .accessibilityHidden(true)
    }
    private var color: Color {
        switch phase { case "needsYou": .orange; case "working": .green; case "waiting": .blue; case "done": .gray; default: .secondary }
    }
}
