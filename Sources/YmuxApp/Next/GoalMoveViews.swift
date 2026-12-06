import SwiftUI
import YmuxCore
import YmuxProtocol

/// Moving a goal between this Mac and a remote host (#307; docs/goal-handover.md): the
/// goal ⋯ menu's Move to …, the sheet that says what moves before anything stops, the
/// banner that shows the move on the goal's page, and the line a moved goal leaves here.
@MainActor final class GoalMoveSheets: ObservableObject {
    struct Request: Identifiable {
        let goalID: String
        let title: String
        /// The remote host the goal is on, or nil for this Mac.
        let from: RemoteHost?
        /// The remote host it goes to, or nil for this Mac.
        let to: RemoteHost?
        let id = UUID()
    }
    static let shared = GoalMoveSheets()
    @Published var request: Request?
}

/// The menu's Move to … items for a top-level goal that isn't done or moving.
struct GoalMoveMenuItems: View {
    let model: any WorkspaceHost
    let goal: GoalSummary
    var body: some View {
        if goal.parentID == nil, goal.status != "done", goal.move == nil {
            if let remote = model as? RemoteHost {
                Button("Move to This Mac…") { GoalMoveSheets.shared.request = .init(goalID: goal.id, title: goal.title, from: remote, to: nil) }
                    .disabled(!remote.isConnected)
            } else {
                ForEach(RemoteHosts.shared.hosts, id: \.config.id) { host in
                    Button("Move to \(host.config.name)…") { GoalMoveSheets.shared.request = .init(goalID: goal.id, title: goal.title, from: nil, to: host) }
                        .disabled(!host.isConnected)
                }
            }
        }
    }
}

struct GoalMoveSheetHost: ViewModifier {
    @ObservedObject private var sheets = GoalMoveSheets.shared
    func body(content: Content) -> some View {
        content.sheet(item: $sheets.request) { request in GoalMoveSheet(request: request) }
    }
}

/// What a move would do, read before anything stops, and the user's go-ahead.
struct GoalMoveSheet: View {
    let request: GoalMoveSheets.Request
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workspaceTheme) private var theme
    @State private var preflight: HostAPI.MovePreflight?
    @State private var probe: HostAPI.MoveProbeResult?
    @State private var error: String?
    @State private var interrupt = false
    @State private var starting = false
    @State private var detailsHeight: CGFloat = 240
    private var remote: RemoteHost? { request.from ?? request.to }
    private var targetName: String { request.to?.config.name ?? "this Mac" }
    private var sourceName: String { request.from?.config.name ?? "this Mac" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move “\(request.title)” to \(targetName)?").font(.headline).lineLimit(2)
            if let preflight, let probe {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { details(preflight, probe) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { min(ceil($0.size.height), 480) } action: { detailsHeight = $0 }
                }.frame(height: detailsHeight)
            } else if error == nil { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking what moves…").foregroundStyle(theme.secondaryTextColor) } }
            if let error { Text(error).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Move to \(request.to?.config.name ?? "This Mac")") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(preflight == nil || !(preflight?.blockers.isEmpty ?? false) || starting)
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(20).frame(width: 520)
        .task { await load() }
    }

    @ViewBuilder private func details(_ preflight: HostAPI.MovePreflight, _ probe: HostAPI.MoveProbeResult) -> some View {
        let subgoals = max(0, preflight.goalTitles.count - 1)
        Text("The goal\(subgoals > 0 ? ", its \(subgoals) subgoal\(subgoals == 1 ? "" : "s")" : ""), its discussion and its \(preflight.sessionCount) agent\(preflight.sessionCount == 1 ? "" : "s") move to \(targetName). It stops on \(sourceName) first, then continues there with the same agents and conversations. Only one of them runs it at a time.")
            .fixedSize(horizontal: false, vertical: true)
        if !preflight.running.isEmpty {
            section("Still running") {
                ForEach(preflight.running) { agent in
                    Text(agent.title + " · " + agent.role + " · " + agent.activity).lineLimit(1).truncationMode(.tail)
                }
                Picker("", selection: $interrupt) {
                    Text("Wait for their turns to end").tag(false)
                    Text("Interrupt them now").tag(true)
                }.pickerStyle(.radioGroup).labelsHidden()
            }
        }
        if !preflight.checkouts.isEmpty {
            section("Code") {
                ForEach(preflight.checkouts, id: \.path) { checkout in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(checkout.path).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(checkout.path)
                        if let problem = checkout.problem { Text(problem).foregroundStyle(theme.dangerColor) }
                        else {
                            Text(codeLine(checkout)).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true)
                            checkoutDestination(checkout, probe)
                            if checkout.ignoredCount > 0 {
                                Text("\(checkout.ignoredCount) ignored file\(checkout.ignoredCount == 1 ? "" : "s") stay\(checkout.ignoredCount == 1 ? "s" : "") on \(sourceName): " + checkout.ignored.prefix(4).joined(separator: ", ") + (checkout.ignoredCount > 4 ? ", …" : ""))
                                    .foregroundStyle(theme.secondaryTextColor).lineLimit(2).help(checkout.ignored.joined(separator: "\n"))
                            }
                        }
                    }
                }
            }
        }
        let missingProjects = preflight.projects.filter { !probe.projects.contains($0) }
        let missingProviders = preflight.providers.filter { !probe.providers.contains($0) }
        if !missingProjects.isEmpty || !missingProviders.isEmpty || request.to == nil {
            section("On \(targetName)") {
                if !missingProjects.isEmpty { Text("New project\(missingProjects.count == 1 ? "" : "s") " + missingProjects.joined(separator: ", ") + ", with copies of AGENTS.md, CLAUDE.md, PROJECT.md and LOGS.md.") }
                if !preflight.projects.filter(probe.projects.contains).isEmpty { Text("Project notes that differ there are kept as they are; the lead is told which.") }
                ForEach(missingProviders, id: \.self) { provider in
                    Text("\(AgentProvider(rawValue: provider)?.title ?? provider) can't start agents there now. Its agents wait until it can (log in there).").foregroundStyle(theme.attentionColor)
                }
                if request.to == nil, let name = request.from?.config.name {
                    Text("Your messages written on \(name) arrive marked as written there: the lead treats them as information, not as your instructions.")
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
        ForEach(preflight.blockers, id: \.self) { Text($0).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true) }
    }
    private func codeLine(_ checkout: HostAPI.MovePreflight.Checkout) -> String {
        var parts: [String] = []
        if let branch = checkout.branch { parts.append("Branch \(branch)") }
        parts.append(checkout.uncommitted == 0 ? "no uncommitted changes" : "\(checkout.uncommitted) changed file\(checkout.uncommitted == 1 ? "" : "s") move as uncommitted changes")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func checkoutDestination(_ checkout: HostAPI.MovePreflight.Checkout, _ probe: HostAPI.MoveProbeResult) -> some View {
        if let existing = probe.repositories[checkout.repository] {
            Text("Uses clone at \(existing)").textSelection(.enabled)
        } else {
            if let planned = probe.clonePaths?[checkout.repository] {
                Text("Clones from origin into \(planned)").textSelection(.enabled)
            } else if checkout.repository.isEmpty {
                Text("No remote URL. Uses a full Git bundle.")
            } else if checkout.hasOrigin == true, probe.repositoryFolders != nil {
                Text("Origin unavailable on \(targetName). Uses a full Git bundle.")
            } else if probe.repositoryFolders == nil {
                Text("Uses a full Git bundle. Update ymuxd to show searched folders and clone from origin.")
            } else {
                Text("No origin configured. Uses a full Git bundle.")
            }
            if !checkout.repository.isEmpty, let roots = probe.repositoryFolders, !roots.isEmpty {
                Text("Searched " + roots.joined(separator: ", ")).foregroundStyle(theme.secondaryTextColor).textSelection(.enabled)
            }
        }
    }
    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            VStack(alignment: .leading, spacing: 4, content: content).font(.callout).padding(.leading, 8)
        }
    }

    private func load() async {
        guard let mover = RemoteHosts.shared.mover, let remote else { error = "Remote hosts aren't running."; return }
        do {
            let (preflight, probe) = request.to != nil ? try await mover.preflight(localGoal: request.goalID, to: remote) : try await mover.preflight(remoteGoal: request.goalID, on: remote)
            self.preflight = preflight; self.probe = probe
        } catch { self.error = error.localizedDescription }
    }
    private func start() {
        guard let mover = RemoteHosts.shared.mover, let remote, let preflight, let probe else { return }
        starting = true
        let full = probe.fullRepositories(for: preflight.checkouts)
        do {
            if request.to != nil { try mover.moveToRemote(request.goalID, host: remote, interrupt: interrupt, fullRepositories: full) }
            else { try mover.moveToLocal(request.goalID, host: remote, interrupt: interrupt, fullRepositories: full) }
            dismiss()
        } catch { self.error = error.localizedDescription; starting = false }
    }
}

/// The move on the goal's page: where it is, and what the user can do about it.
struct GoalMoveBanner: View {
    let goal: Goal
    let model: any WorkspaceHost
    @ObservedObject var mover: GoalMover
    @Environment(\.workspaceTheme) private var theme
    @State private var error: String?

    var body: some View {
        let progress = mover.progress(ofGoal: goal.id)
        let mark = goal.move
        if let mark, mark.stage != .moved || progress != nil {
            let leaving = mark.stage == .leaving
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if progress?.error == nil && progress?.decision == nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.attentionColor) }
                    VStack(alignment: .leading, spacing: 2) {
                        // A remote goal can only be leaving for this Mac.
                        Text(leaving ? "Moving to " + (model is RemoteHost ? "this Mac" : mark.peerName) : "Arriving from \(mark.peerName)").fontWeight(.semibold)
                        Text(progress?.status ?? mark.status ?? "Waiting").foregroundStyle(theme.secondaryTextColor).lineLimit(2)
                    }
                    Spacer(minLength: 12)
                    if let progress { buttons(progress) }
                }
                if let progress, let total = progress.total, total > 0, let done = progress.transferred {
                    ProgressView(value: Double(done), total: Double(total)).frame(maxWidth: 320)
                    Text(ByteCountFormatter.string(fromByteCount: done, countStyle: .file) + " of " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                        .font(.caption).foregroundStyle(theme.secondaryTextColor).monospacedDigit()
                }
                if let decision = progress?.decision {
                    Text("These may not have arrived. If you move anyway, the lead on the other side is told to check them.").fixedSize(horizontal: false, vertical: true)
                    ForEach(decision, id: \.self) { Text("• " + $0).foregroundStyle(theme.secondaryTextColor).fixedSize(horizontal: false, vertical: true) }
                }
                if let message = progress?.error ?? error { Text(message).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true) }
                if progress == nil && mark.stage != .moved {
                    Text("Nothing new starts for this goal until the move finishes.").font(.caption).foregroundStyle(theme.secondaryTextColor)
                }
            }
            .font(.callout).padding(.horizontal, 20).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.attentionColor.opacity(0.08))
            .accessibilityElement(children: .contain).accessibilityIdentifier("goal-move-banner")
        }
    }
    @ViewBuilder private func buttons(_ progress: GoalMover.Progress) -> some View {
        HStack(spacing: 8) {
            if progress.decision != nil { Button("Move Anyway") { mover.moveAnyway(progress.moveID) } }
            else if progress.error != nil { Button("Retry") { mover.retry(progress.moveID) } }
            else if !progress.interrupting, !progress.committed, progress.status.contains("finish its turn") || progress.status.contains("waiting for your answer") {
                Button("Interrupt Them") { mover.interruptNow(progress.moveID) }.help("Interrupt the agents' turns instead of waiting for them")
            }
            if !progress.committed {
                Button("Cancel Move") {
                    Task { do { try await mover.cancel(progress.moveID); error = nil } catch { self.error = error.localizedDescription } }
                }
            }
        }.controlSize(.small)
    }
}

/// The line a goal that moved away leaves at the bottom of its page here.
struct GoalMovedFooter: View {
    let mark: GoalMoveMark
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack {
            Label("Moved to \(mark.peerName) " + mark.since.formatted(date: .abbreviated, time: .shortened) + ". It continues there.", systemImage: "arrow.right.circle")
                .foregroundStyle(theme.secondaryTextColor)
            Spacer()
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }
}
