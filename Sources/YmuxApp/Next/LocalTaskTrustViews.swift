import SwiftUI
import YmuxCore
import YmuxProtocol

/// Trusting a remote goal's local tasks (#362; docs/local-tasks.md, "Trusted goals"): the goal ⋯
/// menu's toggle, the confirmation that says what trust does, the mark on the goal's page and the list
/// in Settings → Remote hosts. Trust is set only here, on this Mac; the remote host never learns of it.

/// The confirmation, asked from a menu or a request's card and shown once at the window's root.
@MainActor final class LocalTaskTrustPrompt: ObservableObject {
    struct Request: Identifiable {
        let goalID: String
        let goalTitle: String
        let host: RemoteHost
        /// Run and Trust: this request runs first, as Run on This Mac.
        var runFirst: (() throws -> Void)?
        let id = UUID()
    }
    static let shared = LocalTaskTrustPrompt()
    @Published var request: Request?
    func ask(goalID: String, title: String, host: RemoteHost, runFirst: (() throws -> Void)? = nil) {
        request = Request(goalID: goalID, goalTitle: title, host: host, runFirst: runFirst)
    }

    static func message(_ request: Request) -> String {
        let host = request.host.config.name
        return (request.runFirst == nil ? "" : "This step runs now. ")
            + "From now on, when this goal's lead on \(host) asks this Mac for a step, ymux starts a background goal here to do it without asking you. "
            + "It runs like Run on This Mac, with the same access as your other goals here, on text an agent wrote. "
            + "At most \(LocalTaskRunner.trustedRunLimit) run at once; more wait for you. "
            + "Trust ends when the goal is done or leaves \(host), or when you remove the host. Stop trusting it at any time from the goal's ⋯ menu, its page or Settings → Remote hosts."
    }
    /// The user's go-ahead.
    static func confirm(_ request: Request) {
        guard let runner = RemoteHosts.shared.localTasks else { return }
        do {
            try request.runFirst?()
            try runner.trustGoal(request.goalID, on: request.host)
        } catch { request.host.ui.errorMessage = error.localizedDescription }
    }
}

struct LocalTaskTrustPromptHost: ViewModifier {
    @ObservedObject private var prompt = LocalTaskTrustPrompt.shared
    func body(content: Content) -> some View {
        content.alert(prompt.request.map { ($0.runFirst == nil ? "Trust local tasks from “" : "Run this step and trust “") + $0.goalTitle + "”?" } ?? "",
                      isPresented: Binding(get: { prompt.request != nil }, set: { if !$0 { prompt.request = nil } }), presenting: prompt.request) { request in
            Button("Cancel", role: .cancel) {}
            Button(request.runFirst == nil ? "Trust This Goal" : "Run and Trust") { LocalTaskTrustPrompt.confirm(request) }
        } message: { request in
            Text(LocalTaskTrustPrompt.message(request))
        }
    }
}

/// The goal ⋯ menu's checkmark item, on a remote goal that isn't done.
struct LocalTaskTrustMenuItem: View {
    let model: any WorkspaceHost
    let goal: GoalSummary
    var body: some View {
        if let remote = model as? RemoteHost, let runner = RemoteHosts.shared.localTasks, goal.status != "done" {
            let hostID = remote.config.id, goalID = goal.id, title = goal.title
            // Menu content can outlive the summary that built it (#335): read the runner each time.
            Toggle("Trust Local Tasks from This Goal", isOn: Binding(get: { runner.isTrusted(host: hostID, goal: goalID) }, set: { on in
                if on { LocalTaskTrustPrompt.shared.ask(goalID: goalID, title: title, host: remote) }
                else { do { try runner.untrustGoal(host: hostID, goal: goalID) } catch { remote.ui.errorMessage = error.localizedDescription } }
            }))
            .disabled(remote.hello?.supports(.goalLocalTasks) != true && !runner.isTrusted(host: hostID, goal: goalID))
            .help("Steps this goal's lead asks this Mac for start here without asking you")
        }
    }
}

/// On a trusted goal's page, in its local tasks box: the mark and one click to stop trusting it.
struct LocalTaskTrustBadge: View {
    let goalID: String
    let host: RemoteHost
    @ObservedObject var runner: LocalTaskRunner
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack(spacing: 6) {
            Label("Trusted", systemImage: "checkmark.shield").labelStyle(.titleAndIcon)
                .font(.caption.weight(.medium)).foregroundStyle(theme.secondaryTextColor)
                .help("This goal's requests start on this Mac without asking you, at most \(LocalTaskRunner.trustedRunLimit) at once. Only this Mac knows it's trusted.")
            Button("Stop Trusting") {
                do { try runner.untrustGoal(host: host.config.id, goal: goalID) } catch { host.ui.errorMessage = error.localizedDescription }
            }
            .buttonStyle(.link).font(.caption)
            .help("The goal's next request waits for you again; tasks already running keep running")
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("local-task-trust")
    }
}

/// Settings → Remote hosts: the host's trusted goals, each with Stop Trusting.
struct TrustedLocalTaskGoalsList: View {
    @ObservedObject var runner: LocalTaskRunner
    let host: RemoteHost
    var body: some View {
        let trusted = runner.trustedGoals(host: host.config.id)
        if !trusted.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label("Trusted goals: their local tasks start on this Mac without asking", systemImage: "checkmark.shield")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(trusted) { entry in
                    HStack {
                        Text(host.view.state.goals?.first { $0.id == entry.goalID }?.title ?? entry.goalTitle).font(.callout).lineLimit(1)
                        Text("since " + entry.trustedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop Trusting") { try? runner.untrustGoal(host: entry.hostID, goal: entry.goalID) }.controlSize(.small)
                    }
                }
            }
            .padding(.top, 2)
            .accessibilityIdentifier("trusted-goals-" + host.config.id)
        }
    }
}
