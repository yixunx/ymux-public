import SwiftUI
import Combine
import YmuxCore

struct SessionModelBadge: View {
    let session: Session
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let label = session.modelChoice?.label ?? "Codex · provider default"
        Label {
            Text(session.modelChoice?.shortLabel ?? label)
        } icon: {
            HarnessGlyph(provider: session.provider).frame(width: 12, height: 12)
        }
        .foregroundStyle(theme.secondaryTextColor)
        .font(.system(size: 10, weight: .medium))
        .lineLimit(1).help(label).accessibilityLabel(label)
    }
}
struct ModelChoicePicker: View {
    @LiveModel var model: any WorkspaceHost
    @Binding var selection: String
    var includeDefault = true
    var readOnly = false
    var body: some View {
        let available = model.view.availableModelChoices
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
/// Settings → Models: the default, and which models and efforts agents may use, by provider.
struct ModelSettings: View {
    let model: Coordinator
    @ObservedObject var selection: SettingsSelection
    @State private var remoteCatalogRevision = 0
    @State private var filter = ""
    var body: some View {
        let provider = selection.modelProvider
        let _ = remoteCatalogRevision
        let all = Dictionary(uniqueKeysWithValues: AgentProvider.allCases.map { ($0, model.modelSettingsRows(provider: $0)) })
        let rows = Self.filtered(all[provider] ?? [], by: filter)
        Form {
            Section {
                ModelChoicePicker(model: model, selection: Binding(get: { model.view.state.settings.defaultModel?.id ?? "" }, set: { value in model.state.settings.defaultModel = model.availableModelChoices.first { $0.id == value } }))
                let problems = model.view.modelSettingProblems
                if !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(problems, id: \.self) { problem in Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    }.font(.callout).textSelection(.enabled).accessibilityIdentifier("model-setting-problems")
                }
            } header: { Text("Default").id("defaultModel") }
            Section {
                Toggle("Show usage limits", isOn: Binding(get: { model.state.settings.showUsageLimits == true },
                                                         set: { model.setUsageLimits($0) }))
                    .accessibilityIdentifier("show-usage-limits")
                ForEach(model.remoteHosts?() ?? [], id: \.config.id) { host in
                    RemoteUsageSetting(host: host, status: host.status)
                }
            } header: { Text("Usage").id("usageLimits") } footer: {
                Text("Check Codex, Claude Code and Antigravity every 15 minutes on each selected host. Show remaining limits in the sidebar toolbar, on paired phones and to agents choosing models.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                ProviderSwitcher(selection: $selection.modelProvider, count: { all[$0]?.count ?? 0 })
                panelDefault
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("Filter models", text: $filter, prompt: Text("Filter models")).textFieldStyle(.plain).labelsHidden()
                            .onExitCommand { filter = "" }.accessibilityIdentifier("model-filter")
                        if !filter.isEmpty {
                            Button { filter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                .buttonStyle(.plain).help("Clear the filter").accessibilityLabel("Clear the filter")
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                    if selection.refreshingModels { ProgressView().controlSize(.small) }
                    Button(selection.refreshingModels ? "Loading…" : "Refresh capabilities") {
                        selection.refreshingModels = true; selection.modelResults = []
                        Task { selection.modelResults = await model.refreshModelCapabilities(); selection.refreshingModels = false }
                    }.disabled(selection.refreshingModels).accessibilityIdentifier("refresh-model-capabilities")
                }
                if !selection.modelResults.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(selection.modelResults) { result in
                            Text(result.message).foregroundStyle(result.outcome == .failed ? Color.red : Color.secondary)
                        }
                    }.font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } header: { Text("Allowed models and efforts").id("allowedModels") } footer: {
                allowedModelsFooter
            }
            if rows.isEmpty {
                Section { Text(emptyText(provider, filtered: all[provider]?.isEmpty == false)).foregroundStyle(.secondary) }
            } else {
                let allowed = Set(model.view.availableModelChoices)
                ForEach(Self.groups(rows)) { group in
                    Section {
                        ForEach(group.rows) { row in
                            ModelSettingsRowView(row: row, allowed: row.hostID.map { Set(model.view.state.settings.remoteChoices(provider, host: $0)) } ?? allowed) { enabled, choice in
                                model.setModelAllowed(row, enabled: enabled, choice: choice)
                            }
                        }
                    } header: { if let title = group.title { Text(title) } }
                }
            }
        }.formStyle(.grouped)
        .onReceive(Publishers.MergeMany((model.remoteHosts?() ?? []).map(\.modelCatalogChanges))) { remoteCatalogRevision += 1 }
    }

    @ViewBuilder var panelDefault: some View {
        let provider = selection.modelProvider
        if provider.canUsePanel {
            VStack(alignment: .leading, spacing: 4) {
                let label = "New \(provider.title) agents open in"
                HStack {
                    Text(label).lineLimit(1)
                    Spacer(minLength: 8)
                    Picker(label, selection: Binding(get: { model.view.state.settings.opensInPanel(provider) }, set: { model.state.settings.setOpensInPanel(provider, $0); model.saveUI() })) {
                        Text("Terminal").tag(false); Text("Chat UI").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .accessibilityIdentifier("panel-default-" + provider.rawValue)
                }
                Text("Switch views from the agent’s ••• menu.")
                    .font(.caption).foregroundStyle(.secondary)
            }.id("agentInterface")
        }
    }

    var allowedModelsFooter: SettingsNote {
        SettingsNote("Enabled combinations are offered to you and to goal owners and managers when they create sessions. Existing sessions keep their choice.")
    }

    private func emptyText(_ provider: AgentProvider, filtered: Bool) -> String {
        if filtered { return "No \(provider.title) models match “\(filter)”." }
        if provider == .agy { return model.view.host.agyProblem ?? "Refresh capabilities to load Antigravity models. If signed out, run agy login in a terminal." }
        return "No \(provider.title) models loaded. Refresh capabilities to load supported models and efforts."
    }

    /// Rows that have every word in the model, vendor, host or an effort.
    static func filtered(_ rows: [ModelSettingsRow], by text: String) -> [ModelSettingsRow] {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return rows }
        return rows.filter { row in
            let all = ([row.capability.model, row.capability.name, row.capability.vendor, row.hostName ?? ""] + row.capability.efforts).joined(separator: " ").lowercased()
            return words.allSatisfy(all.contains)
        }
    }
    private struct Group: Identifiable { let title: String?; var rows: [ModelSettingsRow]; var id: String { title ?? "" } }
    /// Pi's rows by vendor, in their order; the other providers have one group.
    private static func groups(_ rows: [ModelSettingsRow]) -> [Group] {
        rows.reduce(into: []) { groups, row in
            let title = row.capability.provider == .pi ? row.capability.vendor : nil
            if let i = groups.firstIndex(where: { $0.title == title }) { groups[i].rows.append(row) } else { groups.append(Group(title: title, rows: [row])) }
        }
    }
}

/// The providers side by side with how many models each has.
private struct ProviderSwitcher: View {
    @Binding var selection: AgentProvider
    let count: (AgentProvider) -> Int
    var body: some View {
        HStack(spacing: 8) {
            ForEach(AgentProvider.allCases) { provider in
                let selected = provider == selection, count = count(provider)
                Button { selection = provider } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 5) {
                            HarnessGlyph(provider: provider).frame(width: 14, height: 14)
                            Text(provider.title).lineLimit(1)
                        }.font(.callout.weight(selected ? .semibold : .regular))
                        Text("\(count) model\(count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 7)
                    .background(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12)))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(provider.title), \(count) model\(count == 1 ? "" : "s")")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("model-provider-" + provider.rawValue)
            }
        }
    }
}

private struct ModelSettingsRowView: View {
    let row: ModelSettingsRow
    let allowed: Set<ModelChoice>
    /// A nil choice is every effort of the model.
    let set: (Bool, ModelChoice?) -> Void
    var body: some View {
        let capability = row.capability, enabled = capability.choices.contains(where: allowed.contains)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(capability.model).fontWeight(.medium).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(capability.model)
                if let host = row.hostName { HStack(spacing: 4) { Image(systemName: "cloud"); Text("on " + host) }.font(.caption).foregroundStyle(.secondary).help("Enabled only on " + host) }
                Spacer(minLength: 8)
                Toggle("\(capability.provider.title) \(capability.model)", isOn: Binding(get: { enabled }, set: { set($0, nil) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .help(enabled ? "Disable every effort for this model" : "Enable every supported effort for this model")
            }
            if capability.isRetained {
                Text("Older model, no longer a \(capability.provider.title) alias").font(.caption).foregroundStyle(.secondary)
                    .help("\(capability.provider.title) no longer lists this model, but still runs it. ymux keeps it while your settings or agents use it.")
            }
            ChoiceFlow(spacing: 6) {
                ForEach(capability.choices) { choice in
                    EffortChip(title: choice.effort.isEmpty ? "default" : choice.effort, isOn: allowed.contains(choice)) { set(!allowed.contains(choice), choice) }
                }
            }
        }.padding(.vertical, 3)
    }
}

/// An effort that's on has a check mark and the accent color, also while the window is inactive.
private struct EffortChip: View {
    let title: String, isOn: Bool, toggle: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark" : "plus").font(.system(size: 9, weight: .bold)).foregroundStyle(isOn ? Color.accentColor : .secondary)
                Text(title).foregroundStyle(isOn ? .primary : .secondary)
            }
            .font(.callout).padding(.horizontal, 9).padding(.vertical, 3)
            .background(isOn ? Color.accentColor.opacity(0.18) : Color.primary.opacity(hovering ? 0.08 : 0), in: Capsule())
            .overlay(Capsule().strokeBorder(isOn ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.18)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityLabel(title).accessibilityValue(isOn ? "On" : "Off").accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
        .help(isOn ? "Disable \(title)" : "Enable \(title)")
    }
}
