import SwiftUI
import YmuxCore
import YmuxProtocol

/// A remote goal asking this Mac for one step (#313; docs/local-tasks.md): the card on the remote
/// goal's page where the user approves, does or declines it, and the line on the local goal that
/// does it. These buttons are the only way a request runs here: the phone and the remote host
/// have no way to approve one.

extension Notification.Name {
    /// Opens a goal on whichever host has it; the two goals of a local task link to each other.
    static let openGoalOnAnyHost = Notification.Name("ymuxOpenGoalOnAnyHost")
}

/// Which request shows its details on its goal's page; one at a time, so the discussion keeps the
/// room (#332). ⇧⌘J to a request and the capture set it.
@MainActor final class LocalTaskDisclosure: ObservableObject {
    static let shared = LocalTaskDisclosure()
    /// The request's ID.
    @Published var expanded: String?
}

/// The requests of a remote goal and its subgoals, under its Needs-you panel: one box with a row
/// per request, like the Needs-you panel's (#332). A row says what the request waits for and has its
/// one-click buttons (Open, Cancel, Retry); the request's text and a pending one's choices open under
/// it with Review or its disclosure, one request at a time. Many rows scroll inside the box, so the
/// discussion keeps most of the page: a third of it, or three fifths while a request is open, so
/// its choices fit without scrolling inside the box.
struct LocalTaskPanel: View {
    let goal: Goal
    let host: RemoteHost
    @ObservedObject var runner: LocalTaskRunner
    var pageHeight: CGFloat = 800
    @ObservedObject private var disclosure = LocalTaskDisclosure.shared
    @Environment(\.workspaceTheme) private var theme
    @State private var rowsHeight: CGFloat = 0
    /// Inbox mode's card shows this item already (#376).
    @Environment(\.inboxHidden) private var inboxHidden
    var body: some View {
        let tint = theme.attentionPanelOpacity()
        // Open requests and ones this Mac is still acting on; one that ended is its line in the discussion (#330).
        let rows = runner.shownRows(goal, on: host).filter { !(inboxHidden?.coversTask($0.task.id) ?? false) }
        // A trusted goal (#362) keeps the box, with its mark, while it has no request open.
        let trusted = runner.isTrusted(host: host.config.id, goal: goal.id)
        if !rows.isEmpty || trusted {
            let needsYou = rows.contains { $0.status == .needsYou || $0.status == .failed }
            let open = rows.contains { $0.task.id == disclosure.expanded }
            let maxRowsHeight = max(120, pageHeight * (open ? 0.6 : 0.35))
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer").font(.caption).foregroundStyle(needsYou ? theme.attentionColor : theme.secondaryTextColor)
                    Text(rows.count == 1 ? "Local task" : "Local tasks").font(.caption.weight(.semibold)).textCase(.uppercase)
                        .foregroundStyle(needsYou ? theme.attentionColor : theme.secondaryTextColor)
                    Text(rows.isEmpty ? "None open · new ones start on this Mac without asking" : LocalTaskRowStatus.summary(rows.map(\.status)))
                        .font(.caption).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
                    if trusted {
                        Spacer(minLength: 8)
                        LocalTaskTrustBadge(goalID: goal.id, host: host, runner: runner)
                    }
                }
                .accessibilityElement(children: trusted ? .contain : .combine)
                if !rows.isEmpty {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(rows.enumerated()), id: \.element.task.id) { index, row in
                            if index > 0 { Divider().opacity(0.6) }
                            LocalTaskCard(task: row.task, status: row.status, subgoal: row.source.id == goal.id ? nil : row.source.title, host: host, runner: runner,
                                          expanded: Binding(get: { disclosure.expanded == row.task.id }, set: { disclosure.expanded = $0 ? row.task.id : nil }))
                                .id(row.task.id)
                        }
                    }
                    .padding(.trailing, rowsHeight > maxRowsHeight ? 12 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(rowsHeight, maxRowsHeight))
                // The opened request's row at the top, when the rows scroll.
                .onChange(of: disclosure.expanded) { _, id in
                    guard let id, rows.contains(where: { $0.task.id == id }) else { return }
                    Task { @MainActor in withAnimation { proxy.scrollTo(id, anchor: .top) } }
                }
                }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(needsYou ? theme.attentionColor.opacity(tint.fill) : theme.surfaceColor.opacity(0.5)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(needsYou ? theme.attentionColor.opacity(tint.border) : theme.borderColor))
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4)
            .accessibilityElement(children: .contain).accessibilityIdentifier("local-task-panel")
        }
    }
}

/// One request: its row, and under it, when open, the request's text and a pending one's choices.
struct LocalTaskCard: View {
    let task: LocalTask
    let status: LocalTaskRowStatus
    /// The subgoal that asked, when it isn't the page's goal.
    let subgoal: String?
    let host: RemoteHost
    @ObservedObject var runner: LocalTaskRunner
    @Binding var expanded: Bool
    @Environment(\.workspaceTheme) private var theme
    private enum Mode { case choose, myself, decline }
    @State private var mode = Mode.choose
    @State private var projectID: String?
    @State private var modelID: String?
    @State private var text = ""
    @State private var showAll = false
    @State private var confirmCancel = false
    @State private var error: String?
    private var run: LocalTaskRun? { runner.run(host: host.config.id, task: task.id) }
    private var hostName: String { host.config.name }
    private var offline: Bool { host.link != .connected }

    var body: some View {
        let run = run
        VStack(alignment: .leading, spacing: 8) {
            row(run)
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    request
                    if status == .needsYou { choices }
                }
                .padding(.leading, 22).padding(.bottom, 4)
            }
            if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true).padding(.leading, 22) }
        }
        .padding(.vertical, 3)
        .opacity(offline && task.state == .claimed ? 0.6 : 1)
        .accessibilityElement(children: .contain).accessibilityIdentifier("local-task-card")
        .onAppear(perform: choose)
        // This Mac's models load after launch: the lead's suggestion applies once they're there.
        .onChange(of: runner.local.availableModelChoices.count) { _, _ in if modelID == nil, task.state == .pending { modelID = runner.suggestedModel(for: task)?.id } }
        .confirmationDialog("Cancel “\(task.title)”?", isPresented: $confirmCancel) {
            Button("Cancel the Local Task", role: .destructive) { act { try runner.cancel(task, host: host) } }
            Button("Keep It Running", role: .cancel) {}
        } message: {
            Text("Its local goal closes and its agents stop. The lead on \(hostName) is told it was cancelled.")
        }
    }

    // MARK: Parts

    /// The row: what the request is, what it waits for, and its one-click buttons.
    @ViewBuilder private func row(_ run: LocalTaskRun?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Button { expanded.toggle() } label: {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 14, height: 14).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(theme.secondaryTextColor)
            .accessibilityLabel(expanded ? "Hide the request" : "Show the request").help(expanded ? "Hide the request" : "Show the request")
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    statusIcon(run)
                    Text(task.title).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                }
                subtitle(run)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
            .help(task.title)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { expanded.toggle() }
            buttons(run)
        }
        .font(.callout).controlSize(.small)
    }
    @ViewBuilder private func statusIcon(_ run: LocalTaskRun?) -> some View {
        switch status {
        case .needsYou: Image(systemName: "hand.raised").foregroundStyle(theme.attentionColor)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.attentionColor)
        case .sending: ProgressView().controlSize(.mini)
        case .running, .elsewhere: Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(status == .running ? theme.workingColor : theme.secondaryTextColor)
        case .ended: Image(systemName: task.state == .done ? "checkmark.circle" : "xmark.circle").foregroundStyle(theme.secondaryTextColor)
        }
    }
    /// One line under the title: who asks and when, or where it is now.
    @ViewBuilder private func subtitle(_ run: LocalTaskRun?) -> some View {
        let from = "\(task.requester) on \(hostName)" + (subgoal.map { " · subgoal “\($0)”" } ?? "")
        Group {
            switch status {
            case .needsYou:
                TimelineView(.everyMinute) { context in
                    Text("From \(from) · " + Coordinator.shortWait(context.date.timeIntervalSince(task.createdAt)) + " ago" + overLimitText)
                }
            case .failed:
                (Text(run.map(stageText) ?? "") + Text(": ") + Text(run?.error ?? "").foregroundColor(theme.dangerColor)).lineLimit(2)
            case .sending:
                Text(run.map(stageText) ?? "")
            case .running, .elsewhere:
                Text(claimedText + (offline ? " · " + host.reachabilityText : ""))
            case .ended:
                Text(run?.outcome ?? endedText)
            }
        }
        .font(.caption).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
    }
    @ViewBuilder private func buttons(_ run: LocalTaskRun?) -> some View {
        HStack(spacing: 6) {
            switch status {
            case .needsYou:
                if !expanded {
                    Button("Review") { expanded = true }.attentionProminent(theme)
                        .help("Show the request and choose: Run on This Mac, I'll Do It Myself or Decline")
                }
            case .failed:
                if let run {
                    Button("Retry") { runner.retry(run.id) }
                    if run.stage == .claiming || run.stage == .declining {
                        Button("Dismiss") { act { try runner.dismiss(run.id) } }.help("Forget this attempt; the request's choices come back")
                    }
                }
            case .running:
                if let local = localGoal { Button("Open Local Goal") { NotificationCenter.default.post(name: .openGoalOnAnyHost, object: local.id) } }
                Button("Cancel…") { confirmCancel = true }.help("Stop the local goal and tell the lead")
            case .ended:
                if task.state == .done, let id = task.localGoalID, task.claimedBy == runner.localHostID, runner.local.view.hasGoal(id) {
                    Button("Open Local Goal") { NotificationCenter.default.post(name: .openGoalOnAnyHost, object: id) }
                }
            case .sending, .elsewhere:
                EmptyView()
            }
        }
    }
    /// This Mac's local goal for a request it took.
    private var localGoal: Goal? {
        guard task.claimedBy == runner.localHostID else { return nil }
        let id = task.localGoalID ?? run?.localGoalID
        // Through the view, so the row redraws when this goal changes (`ViewTracking`).
        return id.flatMap { id in runner.local.view.goal(id) }
    }
    private var claimedText: String {
        guard status == .running else { return "Running on \(task.claimedByName ?? "another Mac")" }
        let start = "Running on This Mac" + (automatic ? " · " + Self.automaticText : "")
        guard let local = localGoal else { return start }
        // The local goal has the request's title, so the row says only how it's doing.
        return start + " · " + (runner.localStatus[LocalTaskRun.key(host: host.config.id, task: task.id)] ?? runner.local.view.phase(of: local).title)
    }
    /// Started without the user's click: this Mac trusts the goal that asked (#362).
    static let automaticText = "Started automatically (trusted goal)"
    private var automatic: Bool { runner.startedAutomatically(host: host.config.id, task: task.id) }
    /// A trusted goal's request beyond the automatic limit waits for the user, and says so in its row.
    private var overLimitText: String {
        runner.trust(host: host.config.id, goal: task.goalID)?.asked[task.id] == .limit ? " · \(LocalTaskRunner.trustedRunLimit) already running automatically" : ""
    }
    /// The goal that asked: this page's goal or the subgoal.
    private var askingGoalTitle: String { host.view.goal(task.goalID)?.title ?? subgoal ?? "this goal" }
    /// The request's text, as the remote agent wrote it: plain text, never rendered as instructions.
    private var request: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.brief).textSelection(.enabled).lineLimit(showAll ? nil : 6).fixedSize(horizontal: false, vertical: true)
            if task.brief.count > 400 || task.brief.split(separator: "\n").count > 6 {
                Button(showAll ? "Show less" : "Show all") { showAll.toggle() }.buttonStyle(.link).font(.callout)
            }
            (Text("Why \(hostName) can't: ").foregroundColor(theme.secondaryTextColor).fontWeight(.medium) + Text(task.why).foregroundColor(theme.secondaryTextColor))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
    @ViewBuilder private var choices: some View {
        switch mode {
        case .choose:
            let available = runner.local.availableModelChoices
            let projects = runner.local.view.projects.filter { !runner.local.isProjectArchived($0.id) || $0.id == projectID }
            // Only once this Mac's models for that provider have loaded can it say it doesn't have one.
            let loaded = task.model.map { ref in available.contains { $0.provider.rawValue == ref.provider } } ?? false
            let unavailable = loaded && runner.suggestedModel(for: task) == nil ? " It suggested \(task.model!.model), which this Mac doesn't offer." : ""
            if let note = runner.trustNote(for: task, host: host.config.id) {
                Label(note, systemImage: "checkmark.shield").font(.caption).foregroundStyle(theme.attentionColor).fixedSize(horizontal: false, vertical: true)
            }
            Label("Written by an agent on \(hostName), not by you. Run on This Mac starts a background goal here with this text as its task." + unavailable, systemImage: "exclamationmark.shield")
                .font(.caption).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
            let projectPicker = Picker("Project", selection: $projectID) {
                    if projectID == nil { Text("Choose a project…").tag(String?.none) }
                    ForEach(projects) { Text($0.name).tag(Optional($0.id)) }
                }
                .frame(maxWidth: 220).accessibilityLabel("Project on this Mac")
            let modelPicker = Picker("Model", selection: $modelID) {
                    Text("Default model").tag(String?.none)
                    ForEach(available) { Text($0.shortLabel).tag(Optional($0.id)) }
                }
                .frame(maxWidth: 220)
            let pickers = HStack(spacing: 12) { projectPicker; modelPicker }
            let actions = Group {
                Button("Decline…") { text = ""; mode = .decline; error = nil }
                Button("I'll Do It Myself") { text = ""; mode = .myself; error = nil }
                    .help("Do the step yourself and write the result for the lead on \(hostName)")
                if projectID == nil { Text("Choose a project first").font(.caption).foregroundStyle(theme.secondaryTextColor) }
                // Approve this one and trust the goal's later requests (#362), after the confirmation.
                if !runner.isTrusted(host: host.config.id, goal: task.goalID) {
                    Button("Run and Trust…") {
                        guard let projectID else { return }
                        let model = runner.local.availableModelChoices.first { $0.id == modelID }
                        let task = task, host = host, runner = runner
                        LocalTaskTrustPrompt.shared.ask(goalID: task.goalID, title: askingGoalTitle, host: host) {
                            try runner.runOnThisMac(task, host: host, projectID: projectID, model: model)
                        }
                    }
                    .disabled(projectID == nil)
                    .help("Run this step, and start this goal's later requests on this Mac without asking")
                }
                Button("Run on This Mac") {
                    guard let projectID else { return }
                    let model = runner.local.availableModelChoices.first { $0.id == modelID }
                    act { try runner.runOnThisMac(task, host: host, projectID: projectID, model: model) }
                }
                .attentionProminent(theme).disabled(projectID == nil)
                .help("Claim it and start a background goal on this Mac that does it")
            }
            // One line when the page is wide enough, else the buttons under the pickers; in a
            // narrow column (Inbox mode's card, #376) everything one under another.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { pickers; Spacer(minLength: 12); HStack(spacing: 8) { actions } }
                VStack(alignment: .leading, spacing: 8) { pickers; HStack { Spacer(); HStack(spacing: 8) { actions } } }
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 6) { projectPicker; modelPicker }
                    VStack(alignment: .leading, spacing: 6) { actions }
                }
            }
            .controlSize(.small)
        case .myself:
            Text("Do it yourself, then write the result the lead on \(hostName) needs. It's sent as your result from this Mac.").font(.caption).foregroundStyle(theme.secondaryTextColor)
            TextEditor(text: $text).font(.callout).frame(minHeight: 70, maxHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor)).accessibilityLabel("Result")
            HStack {
                Button("Back") { mode = .choose }
                Spacer()
                Button("Send Result") { act { try runner.doItMyself(task, host: host, result: text) } }
                    .attentionProminent(theme).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.controlSize(.small)
        case .decline:
            TextField("Reason for the lead (optional)", text: $text, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
            HStack {
                Button("Back") { mode = .choose }
                Spacer()
                Button("Decline") { act { try runner.decline(task, host: host, reason: text) } }.attentionProminent(theme)
            }.controlSize(.small)
        }
    }
    private func stageText(_ run: LocalTaskRun) -> String {
        if run.error != nil {
            switch run.stage {
            case .claiming: return "Couldn't claim it on \(hostName)"
            case .reporting: return "Couldn't send the result to \(hostName)"
            case .declining: return "Couldn't decline it"
            case .cancelling: return "Couldn't cancel it"
            case .running, .delivered, .closed: break
            }
        }
        let waiting = offline ? "Waiting for \(hostName) to connect" : nil
        switch run.stage {
        case .claiming: return waiting.map { $0 + " to start it here" } ?? "Claiming it on \(hostName)…"
        case .running: return "Running on This Mac"
        case .reporting: return waiting.map { $0 + " to send the result" } ?? "Sending the result to \(hostName)…"
        case .declining: return waiting.map { $0 + " to decline it" } ?? "Declining…"
        case .cancelling: return waiting.map { $0 + " to cancel it" } ?? "Cancelling…"
        case .delivered, .closed: return run.outcome ?? ""
        }
    }
    private var endedText: String {
        switch task.state {
        case .done: return task.by == "user" ? "You did it; the result went to the lead." : "Done on \(task.claimedByName ?? "a Mac"); the result went to the lead."
        case .declined: return "Declined" + (task.result.map { ": " + $0 } ?? ".")
        case .cancelled: return "Cancelled" + (task.result.map { ": " + $0 } ?? ".")
        case .pending, .claimed: return ""
        }
    }

    // MARK: Actions

    /// The suggestions, once: the lead's project (else the remote goal's by name) and model.
    private func choose() {
        guard projectID == nil, task.state == .pending else { return }
        projectID = runner.suggestedProject(for: task, on: host)?.id
        modelID = runner.suggestedModel(for: task)?.id
    }
    private func act(_ body: () throws -> Void) {
        do { try body(); error = nil; mode = .choose } catch { self.error = error.localizedDescription }
    }
}

/// On a local goal that does a step for a remote goal: where the request came from.
struct LocalTaskOriginBanner: View {
    let origin: LocalTaskOrigin
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.up.forward.app").foregroundStyle(theme.secondaryTextColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("A step for “\(origin.goalTitle)” on \(origin.hostName)").fontWeight(.medium)
                Text((origin.automatic == true ? "An agent there asked for it. It started automatically because you trust that goal's requests; you weren't asked about this one." : "An agent there asked for it and you approved it.")
                     + " Its text isn't your instruction. When this goal closes, its result goes back to that goal's lead.")
                    .font(.caption).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button("Open Remote Goal") { NotificationCenter.default.post(name: .openGoalOnAnyHost, object: origin.goalID) }.controlSize(.small)
        }
        .font(.callout).padding(.horizontal, 20).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.surfaceColor.opacity(0.6))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain).accessibilityIdentifier("local-task-origin")
    }
}
