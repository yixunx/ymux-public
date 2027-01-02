import SwiftUI
import Combine
import YmuxCore
import YmuxMac

/// The sidebar's grouping (`@AppStorage`), also set from View → Group Goals By (#290).
enum SidebarGrouping: String, CaseIterable {
    case status, project
    static let key = MacAppearance.grouping
    var title: String { self == .status ? "Status" : "Project" }
}

/// Group goals by status or project, at the trailing end of the sidebar's toolbar (#290).
/// It stays in one place: the Remote hosts button comes and goes to its left.
struct SidebarGroupingMenu: View {
    @Binding var grouping: String
    var body: some View {
        Menu {
            Picker("Group Goals By", selection: $grouping) {
                ForEach(SidebarGrouping.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
            }.pickerStyle(.inline)
        } label: {
            // The symbol's own description ("bulleted list indent") isn't what the button does.
            Label { Text("Group Goals") } icon: { Image(systemName: "list.bullet.indent").accessibilityHidden(true) }
        }
            .menuIndicator(.hidden)
            .help("Group goals by status or project")
            .accessibilityLabel("Group goals")
            .accessibilityValue("By " + (SidebarGrouping(rawValue: grouping) ?? .status).title.lowercased())
    }
}

/// The remote hosts' connection at a glance, in the sidebar's toolbar (#290): a cloud that
/// changes shape with the hosts' state (`RemoteHostsSummary`), orange while one is offline.
/// It opens a popover with each host's state and Retry. The sidebar shows it only while
/// Settings has remote hosts. Each host's `status` publishes only link and queue changes,
/// so a streaming host doesn't redraw it.
struct RemoteHostsButton: View {
    let hosts: [RemoteHost]
    @State private var reachability: [String: RemoteHost.Reachability] = [:]
    @State private var showing = false
    @Environment(\.workspaceTheme) private var theme

    private var summary: RemoteHostsSummary {
        RemoteHostsSummary(hosts.map { .init(name: $0.config.name, reachability: reachability[$0.config.id] ?? $0.reachability) })
    }
    private var changes: AnyPublisher<(String, RemoteHost.Reachability), Never> {
        Publishers.MergeMany(hosts.map { host in host.status.$value.map { (host.config.id, $0.reachability) } }).eraseToAnyPublisher()
    }

    var body: some View {
        let summary = summary
        Button { showing.toggle() } label: {
            Label { Text("Remote Hosts") } icon: { Image(systemName: summary.symbol).accessibilityHidden(true) }
                .foregroundStyle(summary.needsAttention ? theme.attentionColor : theme.secondaryTextColor)
        }
        .help("Remote hosts: " + summary.description)
        .accessibilityLabel("Remote hosts")
        .accessibilityValue(summary.description)
        .onReceive(changes) { id, value in if reachability[id] != value { reachability[id] = value } }
        .popover(isPresented: $showing, arrowEdge: .bottom) { RemoteHostsPopover(hosts: hosts, close: { showing = false }) }
    }
}

/// Each remote host's state, what's waiting to send and Retry; Settings for the rest.
struct RemoteHostsPopover: View {
    let hosts: [RemoteHost]
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remote Hosts").font(.headline)
            ForEach(Array(hosts.enumerated()), id: \.element.config.id) { index, host in
                if index > 0 { Divider() }
                RemoteHostStatusRow(host: host)
            }
            Divider()
            Button("Remote Host Settings…") {
                close()
                let presentation: WindowPresentation = NSApp.isActive ? .userInitiated : .automatic
                if let model = RemoteHosts.shared.localModel {
                    NextSettingsWindow.shared.show(model: model, tab: .remoteHosts, presentation: presentation)
                }
            }
            .buttonStyle(.link)
            .help("Add, edit or remove remote hosts in Settings")
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }
}

/// One host in the popover: its state, when this Mac last had its state, why it's offline,
/// its ymuxd, and commands waiting to send.
struct RemoteHostStatusRow: View {
    @ObservedObject private var status: RemoteStatus
    let host: RemoteHost
    @Environment(\.workspaceTheme) private var theme
    init(host: RemoteHost) { self.host = host; _status = ObservedObject(wrappedValue: host.status) }

    private var waiting: Int { host.queue.filter { if case .markSeen = $0 { return false }; return true }.count }
    var body: some View {
        let reachability = host.reachability
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            RemoteHostStatusGlyph(reachability: reachability)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(host.config.name).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength: 8)
                    if reachability == .connecting || host.isRetrying {
                        ProgressView().controlSize(.small).accessibilityLabel(host.isRetrying ? "Trying again" : "Connecting")
                    } else if reachability == .offline {
                        Button("Retry") { host.reconnectNow() }.controlSize(.small)
                            .help("Connect to \(host.config.name) now")
                    }
                }
                Text(stateLine(reachability)).font(.callout).foregroundStyle(theme.secondaryTextColor)
                if reachability == .offline, let reason = host.offlineReason, !reason.isEmpty {
                    Text(reason).font(.caption).foregroundStyle(theme.secondaryTextColor).lineLimit(3).textSelection(.enabled)
                        .help(reason)
                }
                if waiting > 0 {
                    Text(waiting == 1 ? "1 change waiting to send" : "\(waiting) changes waiting to send")
                        .font(.caption).foregroundStyle(theme.secondaryTextColor)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(host.config.name)
    }
    private func stateLine(_ reachability: RemoteHost.Reachability) -> String {
        if reachability == .connected, let hello = host.hello { return "Connected · ymux \(hello.ymuxVersion) on \(hello.hostName)" }
        return host.reachabilityText + (host.isRetrying ? " · trying again" : "")
    }
}

/// A host's state as a cloud, the same shapes as the Remote hosts button: connected,
/// connecting (a first attempt or Retry), crossed out while offline (orange).
struct RemoteHostStatusGlyph: View {
    let reachability: RemoteHost.Reachability
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        Image(systemName: reachability == .connected ? "icloud" : reachability == .connecting ? "arrow.clockwise.icloud" : "icloud.slash")
            .foregroundStyle(reachability == .offline ? theme.attentionColor : theme.secondaryTextColor)
            .frame(width: 20)
            .accessibilityHidden(true)
    }
}
