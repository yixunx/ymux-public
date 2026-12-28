import Foundation
import YmuxProtocol

/// Wire providers are strings so a future harness cannot break the phone's workspace.
enum ProviderName {
    static func title(_ value: String?) -> String {
        switch value { case "codex", nil, "": "Codex"; case "claude": "Claude Code"; case "pi": "Pi"; case "agy": "Antigravity"; default: "Agent" }
    }
}
struct PhoneModelGroup: Identifiable {
    let id: String
    let title: String?
    let models: [HostAPI.Model]
    static func groups(_ models: [HostAPI.Model]) -> [Self] {
        var order: [String] = [], rows: [String: [HostAPI.Model]] = [:]
        for model in models {
            let vendor = model.model.split(separator: "/", maxSplits: 1).first.map(String.init) ?? "Pi"
            let key = model.provider == "pi" ? "pi/" + vendor : model.provider
            if rows[key] == nil { order.append(key) }; rows[key, default: []].append(model)
        }
        return order.map { key in Self(id: key, title: key.hasPrefix("pi/") ? "Pi · " + key.dropFirst(3) : nil, models: rows[key]!) }
    }
}
