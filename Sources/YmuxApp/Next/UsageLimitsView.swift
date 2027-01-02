import SwiftUI
import Combine
import YmuxCore
import YmuxProtocol

struct RemoteUsageSetting: View {
    let host: RemoteHost
    @ObservedObject var status: RemoteStatus
    @State private var error: String?

    var body: some View {
        if status.value.hello?.supports(.usageLimits) == true {
            Toggle("Show usage limits on \(host.config.name)", isOn: Binding(get: {
                status.value.usageLimits != nil
            }, set: { enabled in
                error = nil
                Task {
                    do { try await host.client.setUsageLimits(enabled) }
                    catch { self.error = error.localizedDescription }
                }
            })).disabled(status.value.link != .connected)
            if let error { Text(error).foregroundStyle(.orange) }
        }
    }
}

/// Only visibility is observed by the sidebar. Readings change inside the button and popover.
@MainActor @Observable final class SidebarUsage {
    struct Host: Identifiable {
        enum ID: Hashable { case local, remote(String) }
        let id: ID
        let name: String
        let limits: HostAPI.UsageLimits
        let refresh: @MainActor () async throws -> Void

        var hostID: String? {
            if case .remote(let id) = id { return id }
            return nil
        }

        func selection(_ provider: HostAPI.UsageLimits.Provider, _ window: HostAPI.UsageLimits.Window) -> UsageToolbarSelection {
            .init(hostID: hostID, provider: provider.id, group: window.group, label: window.label)
        }

        var description: String {
            let remaining = limits.minimum.map { "\($0)% left" } ?? (limits.refreshing ? "Checking…" : "Unavailable")
            let errors = limits.providers.filter { $0.error != nil }.map(\.name)
            return "\(name): \(remaining)" + (errors.isEmpty ? "" : " · Error: " + errors.joined(separator: ", "))
        }
    }

    private(set) var visible = false
    private(set) var hosts: [Host] = []

    func update(_ hosts: [Host]) {
        self.hosts = hosts
        let enabled = !hosts.isEmpty
        if visible != enabled { visible = enabled }
    }

    private static func reportedLimits(_ value: RemoteStatus.Value) -> HostAPI.UsageLimits? {
        value.link == .connected && value.hello?.supports(.usageLimits) == true ? value.usageLimits : nil
    }

    /// Each source sends its current value on subscription. Combine in Settings order,
    /// with this Mac first, regardless of the order the hosts finish polling.
    static func changes(local: Coordinator?, remotes: [RemoteHost]) -> AnyPublisher<[Host], Never> {
        guard let local else { return Just([]).eraseToAnyPublisher() }
        let first = local.usageChanges.map { limits -> [Host] in
            guard let limits else { return [] }
            return [Host(id: .local, name: "This Mac", limits: limits) { local.refreshUsageLimits() }]
        }.eraseToAnyPublisher()
        return remotes.reduce(first) { result, host in
            let limits = host.status.$value.map(reportedLimits).removeDuplicates()
            return result.combineLatest(limits) { hosts, limits in
                guard let limits else { return hosts }
                return hosts + [Host(id: .remote(host.config.id), name: host.config.name, limits: limits) {
                    try await host.client.refreshUsageLimits()
                }]
            }.eraseToAnyPublisher()
        }
    }

    struct Display {
        let host: Host?
        let limit: UsageToolbarSelection?
        let value: String
        let needsAttention: Bool
        let fallingBack: Bool

        var provider: AgentProvider? { limit?.agent }
    }

    var minimum: Int? { hosts.compactMap(\.limits.minimum).min() }
    var description: String { hosts.map(\.description).joined(separator: "\n") }

    func display(_ pin: UsageToolbarSelection?) -> Display {
        if let pin, let host = hosts.first(where: { $0.hostID == pin.hostID }) {
            let provider = host.limits.providers.first { $0.id == pin.provider }
            let percent = provider.flatMap(pin.window)?.remainingPercent
            return Display(host: host, limit: pin,
                           value: percent.map { "\($0)%" } ?? (provider?.refreshing == true ? "…" : "—"),
                           needsAttention: provider?.error != nil || (percent ?? 100) <= 10, fallingBack: false)
        }

        // Resolve ties in Settings order, then provider and window order.
        let lowest = minimum
        let host = hosts.first { $0.limits.minimum == lowest }
        var limit: UsageToolbarSelection?
        if let lowest, let host {
            for provider in host.limits.providers {
                if let window = provider.windows.first(where: { $0.remainingPercent == lowest }) {
                    limit = host.selection(provider, window)
                    break
                }
            }
        }
        return Display(host: host, limit: limit,
                       value: lowest.map { "\($0)%" } ?? (hosts.contains(where: \.limits.refreshing) ? "…" : "—"),
                       needsAttention: hosts.contains(where: \.limits.hasError) || (lowest ?? 100) <= 10,
                       fallingBack: pin != nil)
    }

    func selection(_ id: Host.ID?, pin: UsageToolbarSelection? = nil) -> Host? {
        hosts.first { $0.id == id } ?? display(pin).host
    }
}

private extension UsageToolbarSelection {
    var agent: AgentProvider? { AgentProvider(rawValue: provider) }

    func title(host: String? = nil) -> String {
        [host, agent?.title ?? provider, group, label].compactMap { $0 }.joined(separator: " · ")
    }
}

struct UsageToolbarButton: View {
    let usage: SidebarUsage
    let compact: Bool
    @AppStorage(MacAppearance.usageToolbar) private var stored = ""
    @State private var showing = false
    @Environment(\.workspaceTheme) private var theme

    private var pin: Binding<UsageToolbarSelection?> {
        Binding(get: { UsageToolbarSelection.read(stored) }, set: { stored = $0?.stored ?? "" })
    }

    var body: some View {
        let selected = pin.wrappedValue
        let display = usage.display(selected)
        let name = display.limit?.title(host: usage.hosts.count > 1 ? display.host?.name : nil)
        let mode = selected == nil || display.fallingBack ? "Lowest remaining" : "Pinned"
        let fallback = display.fallingBack ? "\nPinned host unavailable · showing lowest remaining" : ""
        let summary = "\(mode) · \(name ?? "No readings") (\(display.value))\(fallback)\n\(usage.description)"
        Button { showing.toggle() } label: {
            UsageToolbarLabel(display: display, compact: compact)
                .frame(width: compact ? 40 : nil, height: compact ? 24 : nil, alignment: .trailing)
                .contentShape(Rectangle())
                .foregroundStyle(display.needsAttention ? theme.attentionColor : theme.secondaryTextColor)
        }
        .help("Usage limits · " + summary)
        .accessibilityLabel("Usage limits")
        .accessibilityValue(summary)
        .accessibilityIdentifier("usage-limits")
        .contextMenu {
            choice("Lowest remaining", nil)
            Divider()
            ForEach(usage.hosts) { host in
                if usage.hosts.count > 1 {
                    Section(host.name) { choices(host) }
                } else { choices(host) }
            }
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            UsagePopover(usage: usage, pin: pin).controlSize(.regular)
        }
    }

    private func choice(_ title: String, _ limit: UsageToolbarSelection?) -> some View {
        Toggle(title, isOn: Binding(get: { pin.wrappedValue == limit }, set: { _ in pin.wrappedValue = limit }))
    }

    private func choices(_ host: SidebarUsage.Host) -> some View {
        ForEach(host.limits.providers) { provider in
            ForEach(Array(provider.windows.enumerated()), id: \.offset) { _, window in
                let limit = host.selection(provider, window)
                choice("\(limit.title()) (\(window.remainingPercent)%)", limit)
            }
        }
    }
}

struct UsageToolbarLabel: View {
    let display: SidebarUsage.Display
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 2 : 3) {
            if let provider = display.provider {
                HarnessGlyph(provider: provider).frame(width: compact ? 12 : 14, height: compact ? 12 : 14)
            } else {
                Image(systemName: "gauge.with.dots.needle.50percent")
            }
            Text(display.value).monospacedDigit().font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                .fontWidth(compact && display.value == "100%" ? .condensed : .standard)
        }
        .font(compact ? .callout : .body)
        .fixedSize()
    }
}

private struct UsagePopover: View {
    let usage: SidebarUsage
    @Binding var pin: UsageToolbarSelection?
    @State private var selected: SidebarUsage.Host.ID?
    @State private var errors: [SidebarUsage.Host.ID: String] = [:]

    var body: some View {
        if let host = usage.selection(selected, pin: pin) {
            let limits = host.limits
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    HStack {
                        Text("Usage limits").font(.headline)
                        if usage.hosts.count == 1 { Text(host.name).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer()
                        Button {
                            errors[host.id] = nil
                            Task {
                                do { try await host.refresh() }
                                catch { errors[host.id] = error.localizedDescription }
                            }
                        } label: {
                            Label(limits.refreshing ? "Checking…" : "Refresh", systemImage: "arrow.clockwise")
                        }.disabled(limits.refreshing)
                    }
                    if usage.hosts.count > 1 {
                        let picker = Picker("Host", selection: Binding(get: { host.id }, set: { selected = $0 })) {
                            ForEach(usage.hosts) { Text($0.name).tag($0.id) }
                        }.labelsHidden()
                        if usage.hosts.count <= 3 {
                            ViewThatFits(in: .horizontal) {
                                picker.pickerStyle(.segmented).fixedSize()
                                picker.pickerStyle(.menu)
                            }
                        } else { picker.pickerStyle(.menu) }
                    }
                }.padding(14)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let error = errors[host.id] { Text(error).foregroundStyle(.orange) }
                        ForEach(limits.providers) { provider in
                            if provider.id != limits.providers.first?.id { Divider() }
                            UsageProviderView(host: host, provider: provider, pin: $pin)
                        }
                    }.padding(14)
                }.frame(maxHeight: 470).id(host.id)
                Divider()
                HStack(spacing: 5) {
                    Text("Toolbar:").foregroundStyle(.secondary)
                    if let pin {
                        let source = usage.hosts.first { $0.hostID == pin.hostID }
                        let hostName = source == nil ? "Host unavailable" : (usage.hosts.count > 1 ? source?.name : nil)
                        if let agent = pin.agent { HarnessGlyph(provider: agent).frame(width: 13, height: 13) }
                        ViewThatFits(in: .horizontal) {
                            Text(pin.title(host: hostName)).fixedSize()
                            Text([hostName, pin.group ?? pin.agent?.title, pin.label].compactMap { $0 }.joined(separator: " · "))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .help(pin.title(host: source?.name))
                        Spacer(minLength: 0)
                        Button("Use lowest") { self.pin = nil }.controlSize(.small).fixedSize()
                    } else {
                        Text("Lowest remaining")
                        Spacer()
                        Text("Click a limit to pin").foregroundStyle(.secondary)
                    }
                }
                .font(.callout).padding(.horizontal, 14).frame(height: 38)
            }
            .frame(width: 396)
            .fixedSize(horizontal: false, vertical: true)
            // Pin the initial choice and any fallback after a host disconnects.
            .onChange(of: host.id, initial: true) { selected = host.id }
        }
    }
}

private struct UsageProviderView: View {
    let host: SidebarUsage.Host
    let provider: HostAPI.UsageLimits.Provider
    @Binding var pin: UsageToolbarSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if let agent = AgentProvider(rawValue: provider.id) {
                    HarnessGlyph(provider: agent).frame(width: 16, height: 16)
                }
                Text(provider.name).fontWeight(.semibold)
                Spacer()
                if provider.refreshing { ProgressView().controlSize(.small) }
                else if let date = provider.updatedAt {
                    Text("\(provider.error == nil ? "Updated" : "Stale") \(date, style: .relative) ago")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(provider.windows.enumerated()), id: \.offset) { index, window in
                if let group = window.group, index == 0 || provider.windows[index - 1].group != group {
                    Text(group).font(.callout).foregroundStyle(.secondary)
                }
                let limit = host.selection(provider, window)
                UsageWindowRow(window: window, pinned: pin == limit) {
                    pin = pin == limit ? nil : limit
                }
            }
            if let error = provider.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct UsageWindowRow: View {
    let window: HostAPI.UsageLimits.Window
    let pinned: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                Text(window.label).frame(width: 50, alignment: .leading)
                ProgressView(value: Double(window.remainingPercent), total: 100)
                    .tint(window.remainingPercent <= 10 ? .orange : .accentColor)
                Text("\(window.remainingPercent)%").monospacedDigit().frame(width: 36, alignment: .trailing)
                Group {
                    if let reset = window.resetsAt {
                        Text("Resets \(reset.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                    } else { Text("Reset unknown") }
                }.foregroundStyle(.secondary).font(.caption).frame(width: 143, alignment: .trailing)
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.accentColor : .secondary)
                    .opacity(pinned || hovering ? 1 : 0).frame(width: 13).accessibilityHidden(true)
            }
            .font(.callout).lineLimit(1)
            .padding(.horizontal, 5).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(pinned ? Color.accentColor.opacity(0.13) : Color.primary.opacity(hovering ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(pinned ? "Pinned to toolbar · click to use lowest" : "Show in toolbar")
        .accessibilityAddTraits(pinned ? .isSelected : [])
        .accessibilityHint(pinned ? "Use lowest remaining" : "Show in toolbar")
    }
}
