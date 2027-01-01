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

extension EnvironmentValues {
    /// NavigationSplitView doesn't pass the outer projects/update banner's
    /// bottom safe area through to the sidebar's own inset.
    @Entry var workspaceBannerHeight: CGFloat = 0
}

struct UsageFooter: View {
    let model: Coordinator
    let hosts: [RemoteHost]
    @State private var local: HostAPI.UsageLimits?
    @State private var remote: [String: HostAPI.UsageLimits] = [:]
    @Environment(\.workspaceBannerHeight) private var bannerHeight

    private var changes: AnyPublisher<(String, HostAPI.UsageLimits?), Never> {
        Publishers.MergeMany(hosts.map { host in
            host.status.$value.map { value in
                let visible = value.link == .connected && value.hello?.supports(.usageLimits) == true
                return (host.config.id, visible ? value.usageLimits : nil)
            }
        }).eraseToAnyPublisher()
    }

    var body: some View {
        let reporting = hosts.filter { remote[$0.config.id] != nil }
        VStack(spacing: 0) {
            if let local { UsageButton(name: "This Mac", limits: local) { model.refreshUsageLimits() } }
            ForEach(reporting, id: \.config.id) { host in
                if let limits = remote[host.config.id] {
                    UsageButton(name: host.config.name, limits: limits) { try await host.client.refreshUsageLimits() }
                }
            }
        }
        .padding(.bottom, local == nil && reporting.isEmpty ? 0 : bannerHeight)
        .onReceive(model.usageChanges) { if local != $0 { local = $0 } }
        .onReceive(changes) { id, value in if remote[id] != value { remote[id] = value } }
    }
}

private struct UsageButton: View {
    let name: String
    let limits: HostAPI.UsageLimits
    let refresh: () async throws -> Void
    @State private var showing = false
    @State private var error: String?
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "gauge.with.dots.needle.50percent")
                Text(name).lineLimit(1)
                Spacer(minLength: 4)
                if limits.hasError { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.attentionColor) }
                Text(limits.minimum.map { "\($0)% left" } ?? (limits.refreshing ? "Checking…" : "Unavailable"))
                    .monospacedDigit().fontWeight(.medium)
                Image(systemName: "chevron.up").font(.caption2)
            }
            .font(.callout).foregroundStyle(theme.secondaryTextColor)
            .padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Usage limits on \(name) · lowest remaining percentage")
        .accessibilityIdentifier("usage-limits-\(name)")
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(spacing: 0) {
                HStack {
                    Text("Usage limits").font(.headline)
                    Text(name).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button {
                        error = nil
                        Task {
                            do { try await refresh() }
                            catch { self.error = error.localizedDescription }
                        }
                    } label: {
                        Label(limits.refreshing ? "Checking…" : "Refresh", systemImage: "arrow.clockwise")
                    }.disabled(limits.refreshing)
                }.padding(14)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let error { Text(error).foregroundStyle(.orange) }
                        ForEach(limits.providers) { provider in
                            if provider.id != limits.providers.first?.id { Divider() }
                            UsageProviderView(provider: provider)
                        }
                    }.padding(14)
                }.frame(maxHeight: 470)
            }.frame(width: 376)
        }
    }
}

private struct UsageProviderView: View {
    let provider: HostAPI.UsageLimits.Provider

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
                HStack(spacing: 9) {
                    Text(window.label).frame(width: 50, alignment: .leading)
                    ProgressView(value: Double(window.remainingPercent), total: 100)
                        .tint(window.remainingPercent <= 10 ? .orange : .accentColor)
                    Text("\(window.remainingPercent)%").monospacedDigit().frame(width: 36, alignment: .trailing)
                    Group {
                        if let reset = window.resetsAt {
                            Text("Resets \(reset.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                        } else { Text("Reset unknown") }
                    }.foregroundStyle(.secondary).font(.caption).frame(width: 143, alignment: .trailing)
                }.font(.callout)
            }
            if let error = provider.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
