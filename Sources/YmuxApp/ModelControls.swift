import SwiftUI
import Combine
import YmuxCore

struct SessionModelBadge: View {
    let session: Session
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        // The provider color marks only the icon; the text takes the theme's, so it
        // stays readable on light themes (#216).
        Label {
            Text(session.modelChoice.map { "\($0.model) · \($0.effort.isEmpty ? "default" : $0.effort)" } ?? "Codex · provider default")
                .foregroundStyle(theme.secondaryTextColor)
        } icon: {
            Image(systemName: session.provider.symbol)
                .foregroundStyle(session.provider == .claude ? Color.orange : session.provider == .pi ? Color.purple : Color.mint)
        }
            .font(.system(size: 10, weight: .medium))
            .lineLimit(1).help(session.modelChoice?.label ?? "Codex · provider default")
            .accessibilityLabel(session.modelChoice?.label ?? "Codex · provider default")
    }
}
struct ModelChoicePicker: View {
    @LiveModel var model: any WorkspaceHost
    @Binding var selection: String
    var includeDefault = true
    var readOnly = false
    var body: some View {
        let available = model.view.availableModelChoices.filter { !readOnly || $0.provider != .agy }
        Picker("Model and effort", selection: $selection) {
            if includeDefault { Text(model.view.defaultModelChoice.map { "App default (\($0.shortLabel))" } ?? "App default").tag("") }
            // A native Picker does not expose selectable tags inside nested
            // Sections. Keep each vendor at the same level as Codex/Claude.
            let retained = Set((model.view.state.settings.modelCatalog ?? []).filter(\.isRetained).map(\.id))
            ForEach(ModelGroup.groups(AgentProvider.allCases.flatMap { provider in available.filter { $0.provider == provider } })) { group in
                Section(group.choices.first?.provider == .pi ? "Pi · " + group.title : group.title) {
                    ForEach(group.choices) { choice in Text(choice.label + (retained.contains("\(choice.provider.rawValue)/\(choice.model)") ? " (older model)" : "")).tag(choice.id) }
                }
            }
        }
    }
}
struct ChangeModelView: View {
    @LiveModel var model: any WorkspaceHost
    let sessionID: String
    @Environment(\.dismiss) var dismiss
    @State private var selection = ""
    @State private var changing = false
    @State private var failure: String?
    @Environment(\.workspaceTheme) private var theme
    private var session: Session? { model.view.session(sessionID) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Change session model").font(.title2.bold())
            if let session { Text(session.title); SessionModelBadge(session: session) }
            ModelChoicePicker(model: model, selection: $selection, includeDefault: false, readOnly: session?.readOnly == true)
            Text("The session keeps its task and conversation. Running work is interrupted and continued with the new choice. Switching providers saves the visible conversation as a checkpoint for the next provider; native histories are retained.").font(.callout).foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(theme.dangerColor).textSelection(.enabled) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(changing)
                Spacer()
                Button(changing ? "Changing…" : "Apply") {
                    guard let choice = model.view.availableModelChoices.first(where: { $0.id == selection }) else { return }
                    changing = true; failure = nil
                    Task { do { try await model.changeModel(sessionID, to: choice); dismiss() } catch { failure = error.localizedDescription }; changing = false }
                }.disabled(changing || !model.view.availableModelChoices.contains { $0.id == selection }).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 560)
            .onAppear { selection = session?.modelChoice?.id ?? model.view.availableModelChoices.first?.id ?? "" }
    }
}
struct ModelSettings: View {
    let model: Coordinator
    @Binding var refreshing: Bool
    @Binding var provider: AgentProvider
    @State private var remoteCatalogRevision = 0
    @State private var refreshResults: [HostModelRefreshResult] = []
    var body: some View {
        let available = model.view.availableModelChoices
        let availableSet = Set(available)
        let _ = remoteCatalogRevision
        let rows = model.modelSettingsRows(provider: provider)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Allowed models and efforts").font(.headline)
                Spacer()
                Button(refreshing ? "Loading…" : "Refresh capabilities") {
                    refreshing = true; refreshResults = []
                    Task { refreshResults = await model.refreshModelCapabilities(); refreshing = false }
                }.disabled(refreshing).accessibilityIdentifier("refresh-model-capabilities")
            }
            if !refreshResults.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(refreshResults) { result in
                            Text(result.message).foregroundStyle(result.outcome == .failed ? Color.red : Color.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption).textSelection(.enabled).frame(height: min(100, CGFloat(refreshResults.reduce(0) { $0 + 1 + $1.message.count / 100 }) * 17))
            }
            let problems = model.view.modelSettingProblems
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(problems, id: \.self) { problem in Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }.font(.caption).textSelection(.enabled).accessibilityIdentifier("model-setting-problems")
            }
            ModelChoicePicker(model: model, selection: Binding(get: { model.view.state.settings.defaultModel?.id ?? "" }, set: { value in model.state.settings.defaultModel = model.availableModelChoices.first { $0.id == value } }))
            Text(provider == .agy ? "Antigravity can read and edit outside the workspace. Enable models or efforts explicitly. Host-only choices apply to the named host. The first session adds ymux hooks and an MCP server to ~/.gemini/config on that host." : "Enabled combinations are offered to you and to goal owners and managers when they create sessions. Existing sessions keep their choice.").font(.caption).foregroundStyle(.secondary)
            Picker("Provider", selection: $provider) {
                ForEach(AgentProvider.allCases) { provider in
                    Text("\(provider.title) (\(model.modelSettingsRows(provider: provider).count))").tag(provider)
                }
            }.pickerStyle(.segmented)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        let capability = row.capability
                        let rowAllowed = row.hostID.map { Set(model.view.state.settings.remoteChoices(provider, host: $0)) } ?? availableSet
                        if provider == .pi && (index == 0 || rows[index - 1].capability.vendor != capability.vendor) {
                            Text(capability.vendor).font(.subheadline.bold()).foregroundStyle(.secondary).padding(.top, index == 0 ? 0 : 8)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(capability.provider.title + " · " + capability.model).font(.caption.bold())
                                if capability.isRetained {
                                    Text("older model, no longer a \(capability.provider.title) alias").font(.caption2).foregroundStyle(.secondary)
                                        .help("\(capability.provider.title) no longer lists this model, but still runs it. ymux keeps it while your settings or agents use it.")
                                }
                                if let host = row.hostName { Text("on " + host).font(.caption2).foregroundStyle(.secondary).help("Enabled only on " + host) }
                                Spacer()
                                let enabled = capability.choices.contains { rowAllowed.contains($0) }
                                Button(enabled ? "Disable model" : "Enable model") {
                                    model.setModelAllowed(row, enabled: !enabled)
                                }
                                .font(.caption)
                                .accessibilityLabel("\(enabled ? "Disable" : "Enable") \(capability.provider.title) \(capability.model)")
                                .help(enabled ? "Disable every effort for this model" : "Enable every supported effort for this model")
                            }
                            HStack {
                                ForEach(capability.choices) { choice in
                                    Toggle(choice.effort.isEmpty ? "default" : choice.effort, isOn: Binding(get: { rowAllowed.contains(choice) }, set: { enabled in
                                        model.setModelAllowed(row, enabled: enabled, choice: choice)
                                    })).toggleStyle(.button).font(.caption)
                                }
                            }
                        }
                    }
                    if rows.isEmpty && provider == .agy {
                        Text(model.view.host.agyProblem ?? "Refresh capabilities to load Antigravity models. If signed out, run agy login in a terminal.").foregroundStyle(.secondary)
                    } else if rows.isEmpty {
                        Text("No \(provider.title) models loaded. Refresh capabilities to load supported models and efforts.").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.scrollIndicators(.visible).frame(maxHeight: .infinity)
        }.onReceive(Publishers.MergeMany((model.remoteHosts?() ?? []).map(\.modelCatalogChanges))) { remoteCatalogRevision += 1 }
    }
}
