import SwiftUI
import YmuxProtocol

/// A restart of the Mac's ymux from this phone (#289), from the request until the Mac is back.
/// The phone can't open ymux; the Mac app quits and opens itself again. The phone only
/// watches for a new instance of the app (`hello`'s `instanceID`) and says how it went.
enum RestartProgress: Equatable {
    /// Asked at `since`; the app that was asked is `from` (its instance ID) at `version`.
    case restarting(since: Date, from: String, version: String)
    /// A new instance answered, at this version.
    case restarted(version: String)
    /// It didn't come back in time; the text says what to do. A new instance still counts later.
    case failed(String, from: String)

    var isRestarting: Bool { if case .restarting = self { true } else { false } }

    /// How long the phone waits for the Mac to come back. Quitting takes a few seconds
    /// (interrupting agents, saving, stopping Codex) and opening ymux about as long again.
    static var timeout: TimeInterval {
        ProcessInfo.processInfo.environment["YMUX_RESTART_TIMEOUT"].flatMap(TimeInterval.init) ?? 120
    }

    /// How long the app that was asked may keep answering before the phone decides it didn't restart.
    static let stillThere: TimeInterval = 30

    /// The next state, given what the connection shows now. Only a different instance means
    /// the app restarted: the old one stays connected for a moment after it said yes.
    static func next(_ current: RestartProgress?, connected: Bool, instanceID: String?, version: String?, mac: String, now: Date, timeout: TimeInterval = timeout) -> RestartProgress? {
        switch current {
        case .restarting(let since, let from, _):
            if connected, let instanceID, instanceID != from { return .restarted(version: version ?? "") }
            // The same app still answering long after it should have quit: it never restarted
            // (the request didn't reach it, or its quit was stopped). A restart drops the
            // connection within seconds.
            if connected, instanceID == from, now.timeIntervalSince(since) > stillThere {
                return .failed("ymux on \(mac) didn't restart. Try again, or restart it on the Mac.", from: from)
            }
            if now.timeIntervalSince(since) > timeout {
                return .failed("ymux on \(mac) hasn't come back after \(Int(timeout)) seconds. It may need to be opened on the Mac; restart.log in its data folder says what happened.", from: from)
            }
            return current
        case .failed(_, let from):
            // It came back late, or someone opened it on the Mac.
            if connected, let instanceID, instanceID != from { return .restarted(version: version ?? "") }
            return current
        default: return current
        }
    }
}

/// The Mac's ymux in the connection sheet: its version, an installed update, and Restart.
struct RestartSection: View {
    let model: AppModel
    @State private var info: HostAPI.RestartInfo?
    @State private var question: HostAPI.RestartInfo?
    @State private var asking = false
    @State private var problem: String?
    private var mac: String { model.hostName ?? model.pairing?.name ?? "your Mac" }
    private var supported: Bool { model.supports(.hostRestart) }
    var body: some View {
        Section {
            if let version = model.macVersion {
                LabeledContent("ymux on \(mac)", value: version).accessibilityIdentifier("macVersion")
            }
            if let installed = info?.installed, model.restart == nil {
                Label("\(installed) is installed. Restart ymux to use it.", systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(.blue).accessibilityIdentifier("updateInstalled")
            }
            progress
            Button { Task { await ask() } } label: {
                HStack { Text("Restart ymux…"); if asking { Spacer(); ProgressView() } }
            }
            .disabled(!supported || model.connection != .connected || asking || model.restart?.isRestarting == true || info?.blocker != nil)
            .accessibilityIdentifier("restartMac")
            // On the button: a sheet attached to a List's Section didn't present.
            .sheet(item: $question) { info in
                RestartMacSheet(info: info, mac: mac) { Task { problem = await model.restartMac() } }
            }
        } header: { Text("ymux") } footer: { Text(footer) }
        .task(id: model.connection == .connected && supported) { await loadInfo() }
        .onChange(of: model.restart) { _, new in if case .restarted = new { Task { await loadInfo() } } }
    }
    @ViewBuilder private var progress: some View {
        switch model.restart {
        case .restarting?:
            HStack(spacing: 10) { ProgressView(); Text("Restarting ymux on \(mac)…") }.accessibilityIdentifier("restartProgress")
        case .restarted(let version)?:
            Label("ymux restarted\(version.isEmpty ? "" : " · \(version)")", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).accessibilityIdentifier("restartDone")
        case .failed(let text, _)?:
            Text(text).font(.callout).foregroundStyle(.orange).accessibilityIdentifier("restartFailed")
        case nil: EmptyView()
        }
    }
    private var footer: String {
        if let problem { return problem }
        if model.knowsFeatures, !supported { return "Update ymux on your Mac to restart it from here." }
        if let blocker = info?.blocker { return blocker }
        return "ymux quits on the Mac and opens again by itself, with the version installed there."
    }
    private func loadInfo() async {
        guard model.connection == .connected, supported else { return }
        if let fresh = try? await model.restartInfo() { info = fresh }
    }
    /// Asks the Mac what a restart would do now, then asks the user.
    private func ask() async {
        asking = true; problem = nil
        defer { asking = false }
        do {
            guard let fresh = try await model.restartInfo() else { return }
            info = fresh
            if let blocker = fresh.blocker { problem = blocker; return }
            question = fresh
        } catch { problem = "Couldn't ask your Mac: " + error.localizedDescription }
    }
}

extension HostAPI.RestartInfo: @retroactive Identifiable { public var id: String { running + (installed ?? "") + agents.map(\.sessionID).joined() } }

/// The question before a restart: what starts, and which agents it interrupts.
struct RestartMacSheet: View {
    let info: HostAPI.RestartInfo
    let mac: String
    let restart: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Restart ymux on \(mac)?").font(.headline)
                    Text("ymux quits as it does when you quit it on the Mac, then opens again by itself.")
                    Text(versions).accessibilityIdentifier("restartVersions")
                    if let warning = info.warning { Text(warning).font(.callout).foregroundStyle(.orange) }
                }
                if !info.agents.isEmpty {
                    Section {
                        ForEach(info.agents) { agent in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(agent.title.isEmpty ? "Untitled agent" : agent.title).lineLimit(1)
                                Text(agent.role + " · " + agent.activity).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("restartAgent-" + agent.title)
                        }
                    } header: {
                        Text(info.agents.count == 1 ? "1 agent is working" : "\(info.agents.count) agents are working")
                    } footer: { Text(Self.agentsNote(info.agents)) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button(role: info.agents.isEmpty ? nil : .destructive) { restart(); dismiss() } label: {
                    Text(info.agents.isEmpty ? "Restart ymux" : "Interrupt and Restart").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("confirmRestart")
                .padding(.horizontal).padding(.bottom, 8).background(.bar)
            }
            .navigationTitle("Restart ymux")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.accessibilityIdentifier("cancelRestart") } }
        }
        .presentationDetents(info.agents.isEmpty ? [.medium, .large] : [.large])
    }
    private var versions: String {
        if let installed = info.installed { return "It starts \(installed), the version now installed, in place of \(info.running)." }
        return "It starts \(info.running) again: no newer version is installed."
    }
    /// What happens to the agents, as the Mac's quit does it.
    static func agentsNote(_ agents: [HostAPI.RunningAgent]) -> String {
        var note = "Restarting interrupts them, as quitting ymux does. Their conversations are kept. When ymux is back, each goal's lead picks its goal up again and hears which of its workers were interrupted; other agents wait for your next message."
        if agents.contains(where: { $0.activity.hasPrefix("Background task") || $0.activity.hasSuffix("background tasks") }) { note += " Claude Code background tasks end with ymux." }
        return note
    }
}
