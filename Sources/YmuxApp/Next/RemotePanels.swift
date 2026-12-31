import SwiftUI
import YmuxCore
import YmuxProtocol

/// The agent panel for a remote goal, laid out like this Mac's (`NextAgentInspector`):
/// the selected agent under a one-line header, a row of tabs for the goal's other agents,
/// its questions and approvals (answered on the host that asked), then its terminal or Chat UI. The
/// agent is the host's client selection, so a canvas card, a tab or a question picks it
/// (#275). The host's link line is in the panel's title strip, where this Mac's panel
/// shows its Codex status.
struct RemoteAgentPanel: View {
    @LiveModel var model: any WorkspaceHost
    let host: RemoteHost
    @ObservedObject private var terminals = RemoteTerminals.shared
    @ObservedObject private var status: RemoteStatus
    @Environment(\.workspaceTheme) private var theme
    init(host: RemoteHost) { self.host = host; _model = LiveModel(wrappedValue: host); _status = ObservedObject(wrappedValue: host.status) }

    var body: some View {
        let goalID = host.ui.selectedGoalID
        VStack(spacing: 0) {
            PendingCommandsList(host: host, goalID: nil).padding(10)
            if let goalID, let session = host.ui.shownAgent(inGoal: goalID) {
                header(session, goalID: goalID)
                Divider()
                if !(session.usesNativeFeed && host.hello?.supports(.agyACP) == true) {
                    AgentRequestsBar(model: host, session: session)
                }
                terminalArea(session)
            } else {
                ContentUnavailableView("No agents yet", systemImage: "terminal", description: Text("This goal's agents show here once its lead starts.")).frame(maxHeight: .infinity)
            }
        }
    }

    private func header(_ s: Session, goalID: String) -> some View {
        let view = host.view, phase = view.phase(of: s)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                phase.mark.help(phase.title)
                VStack(alignment: .leading, spacing: 2) {
                    Text(view.agentName(s)).font(.headline).lineLimit(1).truncationMode(.middle).help(view.agentName(s))
                    HStack(spacing: 6) {
                        ModelChip(session: s)
                        Text(s.activeTurn == nil ? s.activity : "Working").font(.caption).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if s.activeTurn != nil, s.usesNativeFeed, host.hello?.supports(.agyACP) == true {
                    Button { AgentActions.interrupt(host, s) } label: { Image(systemName: "stop.fill") }
                        .help("Interrupt the current turn").accessibilityLabel("Interrupt")
                }
                if s.provider.canUsePanel {
                    Menu { PanelSwitch(model: host, session: s) } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("More").accessibilityLabel("Agent options")
                }
            }
            let tabs = AgentActions.tabs(host, goalID: goalID)
            if tabs.count > 1 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) { ForEach(tabs) { tab in if let agent = host.view.session(tab.id) { agentTab(agent, current: s).id(tab.id) } } }
                    }
                    .onChange(of: s.id, initial: true) { _, id in proxy.scrollTo(id) }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
    /// One click to another of the goal's agents, as on this Mac's panel.
    private func agentTab(_ agent: Session, current: Session) -> some View {
        let selected = agent.id == current.id, view = host.view
        let title = agent.isSideChat ? agent.title : view.agentName(agent)
        return Button { host.ui.openConversation(agent.id) } label: {
            HStack(spacing: 5) {
                if agent.isSideChat { Image(systemName: "text.bubble").font(.caption2) } else { view.phase(of: agent).mark }
                Text(title).lineLimit(1)
            }
            .font(.caption).padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(selected ? theme.selectionColor : theme.surfaceColor))
            .foregroundStyle(selected ? .primary : .secondary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }
    /// The agent's terminal, attached while it shows; switching goals or agents detaches it.
    /// A finished goal's agents stay detached until it's reopened or you press Attach (#277).
    @ViewBuilder private func terminalArea(_ session: Session) -> some View {
        if session.usesNativeFeed {
            if host.hello?.supports(.agyACP) == true {
                AgentSessionFeedView(model: host, session: session)
            } else {
                note(host.isConnected ? "Update ymuxd on \(host.config.name) to view this agent." : "The session shows once \(host.config.name) is connected.")
            }
        } else {
            ptyTerminalArea(session)
        }
    }
    @ViewBuilder private func ptyTerminalArea(_ session: Session) -> some View {
        let key = RemoteTerminals.key(host, session.id)
        let attaches = host.view.attachesTerminalWhenShown(session)
        Group {
            if host.hello?.supports(.terminals) != true {
                note(host.isConnected ? "Update ymuxd on \(host.config.name) to see its agents' terminals (Settings → Remote Hosts)." : "The terminal shows once \(host.config.name) is connected.")
            } else if let terminal = terminals.terminal(host, session) {
                TerminalSurface(terminal: terminal.view).id(key)
            } else if let problem = terminals.terminals[key]?.problem ?? terminals.errors[key] {
                VStack(spacing: 8) { note(problem); Button("Attach again") { terminals.open(host, session) } }
            } else if !attaches {
                VStack(spacing: 8) {
                    Text("Goal is done, so its terminal is closed").font(.callout).foregroundStyle(theme.secondaryTextColor)
                    Button("Attach") { terminals.open(host, session) }.disabled(!host.isConnected).help("Starts this agent's terminal on \(host.config.name)")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                note("Attaching…").onAppear { terminals.open(host, session) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { terminals.closeAll(except: key); if host.hello?.supports(.terminals) == true, attaches { terminals.open(host, session) } }
        // Another agent chosen: its terminal replaces the last one's (#275), unless its goal is done (#277).
        .onChange(of: key) { _, next in terminals.closeAll(except: next); if host.hello?.supports(.terminals) == true, attaches { terminals.open(host, session) } }
        .onChange(of: status.value.link) { _, link in if link == .connected, terminals.terminals[key]?.problem != nil { terminals.open(host, session) } }
        .onDisappear { terminals.closeAll() }
    }
    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(theme.secondaryTextColor).multilineTextAlignment(.center).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A remote host's connection state: name, "Connected" or "Offline · updated …", and why,
/// with the same cloud as the sidebar's Remote hosts button (#290). The agent panel's
/// header shows it for a remote goal, and Settings for each host.
struct RemoteLinkLine: View {
    @ObservedObject private var status: RemoteStatus
    let host: RemoteHost
    @Environment(\.workspaceTheme) private var theme
    init(host: RemoteHost) { self.host = host; _status = ObservedObject(wrappedValue: host.status) }
    var body: some View {
        HStack(spacing: 6) {
            RemoteHostStatusGlyph(reachability: host.reachability)
            Text(host.config.name).fontWeight(.semibold).lineLimit(1)
            Text(host.reachabilityText).foregroundStyle(theme.secondaryTextColor).lineLimit(1)
            if host.reachability == .offline, !host.isRetrying { Button("Retry") { host.reconnectNow() }.buttonStyle(.link).font(.caption) }
        }
        .font(.callout)
        .help(host.offlineReason ?? (host.hello.map { "ymux \($0.ymuxVersion) on \($0.hostName)" } ?? host.config.command))
    }
}

/// The mark on a remote goal's icon (#274): a cloud, crossed out while its host can't be
/// reached, when the goal shows the last copy this Mac saved. The tooltip and the
/// accessibility label name the host. It observes the host's link by itself, so a
/// change redraws the marks, not the rows.
struct RemoteHostMark: View {
    @ObservedObject private var status: RemoteStatus
    let host: RemoteHost
    let size: CGFloat
    /// Outlines it in the sidebar's color, to set it off from the icon it overlaps.
    var halo = false
    @Environment(\.workspaceTheme) private var theme
    init(host: RemoteHost, size: CGFloat, halo: Bool = false) { self.host = host; self.size = size; self.halo = halo; _status = ObservedObject(wrappedValue: host.status) }
    /// Offline also while a retry is under way, so the marks don't flip with each attempt (#290).
    private var offline: Bool { host.reachability == .offline }
    var body: some View {
        Image(systemName: offline ? "icloud.slash.fill" : "icloud.fill")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(theme.secondaryTextColor)
            .shadow(color: halo ? theme.sidebarColor : .clear, radius: 0.6)
            .shadow(color: halo ? theme.sidebarColor : .clear, radius: 0.6)
            .help(Self.help(name: host.config.name, offline: offline, state: host.reachabilityText))
            .accessibilityLabel(offline ? "On \(host.config.name), offline" : "On \(host.config.name)")
    }
    static func help(name: String, offline: Bool, state: String) -> String {
        offline ? "On \(name) · \(state). This is the last copy this Mac saved." : "On \(name)"
    }
}

/// Commands a remote host hasn't confirmed: "Waiting to send" while it's unreachable or
/// before it answers. A reply or a new goal's title can be edited, and any of them
/// deleted, until it starts sending.
struct PendingCommandsList: View {
    @ObservedObject private var status: RemoteStatus
    let host: RemoteHost
    let goalID: String?
    @Environment(\.workspaceTheme) private var theme
    @State private var editing: String?
    @State private var text = ""
    init(host: RemoteHost, goalID: String?) { self.host = host; self.goalID = goalID; _status = ObservedObject(wrappedValue: host.status) }

    private var items: [HostClient.Command] {
        host.queue.filter { command in
            if case .markSeen = command { return false }
            return goalID == nil || RemoteHost.describe(command).goalID == goalID
        }
    }
    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("Waiting to send", systemImage: "clock.arrow.circlepath").font(.caption.weight(.semibold)).foregroundStyle(theme.secondaryTextColor)
                ForEach(items, id: \.requestID) { command in row(command) }
            }
            .padding(10).background(RoundedRectangle(cornerRadius: 8).fill(theme.sidebarColor))
            .accessibilityElement(children: .contain).accessibilityLabel("Waiting to send")
        }
    }
    @ViewBuilder private func row(_ command: HostClient.Command) -> some View {
        let item = RemoteHost.describe(command), sending = host.inFlight == command.requestID
        let editable: Bool = { switch command { case .reply, .replyToAction, .create: return !sending; default: return false } }()
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.title + (goalID == nil ? goalTitle(item.goalID) : "")).font(.caption).foregroundStyle(theme.secondaryTextColor)
                Spacer()
                if sending { ProgressView().controlSize(.mini); Text("Sending").font(.caption).foregroundStyle(theme.secondaryTextColor) }
                else {
                    if editable && editing != command.requestID { Button("Edit") { editing = command.requestID; text = item.text }.buttonStyle(.link).font(.caption) }
                    Button("Delete") { host.removeQueued(command.requestID); if editing == command.requestID { editing = nil } }.buttonStyle(.link).font(.caption)
                }
            }
            if editing == command.requestID {
                TextEditor(text: $text).font(.body).frame(minHeight: 50, maxHeight: 140).scrollContentBackground(.hidden)
                    .background(RoundedRectangle(cornerRadius: 4).fill(theme.backgroundColor))
                HStack { Spacer(); Button("Cancel") { editing = nil }; Button("Save") { host.editQueued(command.requestID, text: text); editing = nil }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }.font(.caption)
            } else if !item.text.isEmpty {
                Text(item.text).lineLimit(4).textSelection(.enabled)
            }
        }
    }
    private func goalTitle(_ id: String?) -> String {
        guard let id, let goal = host.view.goal(id) else { return "" }
        return " · " + goal.title
    }
}
