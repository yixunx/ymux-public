import Foundation

/// One existing Models-settings row. Local choices apply to matching host models;
/// a host-only Pi row is an explicit opt-in for that host alone.
public struct ModelSettingsRow: Identifiable {
    public let capability: ModelCapability
    public let hostID: String?
    public let hostName: String?
    public var id: String { (hostID ?? "local") + "/" + capability.id }
}

extension Coordinator {
    public func modelSettingsRows(provider: AgentProvider) -> [ModelSettingsRow] {
        let local = (state.settings.modelCatalog ?? []).filter { $0.provider == provider }
        var rows = local.map { ModelSettingsRow(capability: $0, hostID: nil, hostName: nil) }
        guard provider == .pi else { return rows }
        let known = Set(local.map(\.model))
        for host in remoteHosts?() ?? [] {
            let choices = host.piModelCatalog.compactMap { m -> ModelChoice? in
                guard m.provider == "pi", !known.contains(m.model), PiCatalog.thinkingLevels.contains(m.effort) else { return nil }
                return ModelChoice(provider: .pi, model: m.model, effort: m.effort)
            }
            for (model, group) in Dictionary(grouping: choices, by: \.model) {
                let efforts = PiCatalog.thinkingLevels.filter { level in group.contains { $0.effort == level } }
                let capability = ModelCapability(provider: .pi, model: model, name: model, efforts: efforts, defaultEffort: efforts.first ?? "off", isDefault: false)
                rows.append(ModelSettingsRow(capability: capability, hostID: host.config.id, hostName: host.config.name))
            }
        }
        return rows.sorted { ($0.capability.vendor, $0.capability.model, $0.hostName ?? "", $0.id) < ($1.capability.vendor, $1.capability.model, $1.hostName ?? "", $1.id) }
    }
    public func setModelAllowed(_ row: ModelSettingsRow, enabled: Bool, choice: ModelChoice? = nil) {
        let capability = row.capability
        let requested = choice.map { [$0] } ?? capability.choices
        guard requested.allSatisfy({ capability.choices.contains($0) }) else { return }
        if let id = row.hostID {
            var allowed = state.settings.remotePiModels?[id] ?? []
            allowed.removeAll { requested.contains($0) }; if enabled { allowed += requested }
            if state.settings.remotePiModels == nil { state.settings.remotePiModels = [:] }
            state.settings.remotePiModels?[id] = allowed
        } else {
            var allowed = state.settings.allowedModels ?? availableModelChoices
            allowed.removeAll { requested.contains($0) }; if enabled { allowed += requested }
            state.settings.allowedModels = allowed
            if !enabled, let current = state.settings.defaultModel, requested.contains(current) { state.settings.defaultModel = nil }
        }
    }
}
