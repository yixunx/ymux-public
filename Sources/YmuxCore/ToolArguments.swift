import Foundation

/// #423: a ymux tool refuses arguments its schema doesn't have, rather than dropping them,
/// so a caller that guessed a name (`description` for a goal's text) learns it at once.
/// Only `executeTool`, the entry of every agent's tool call (Codex, Claude Code, Pi, Antigravity), checks
/// this. The host API (remote hosts, the iPhone) decodes with Codable and keeps ignoring
/// fields it doesn't know, so older and newer clients keep working.
extension Coordinator {
    /// Every ymux tool's argument names, from the lists any role is offered. A name listed
    /// by several roles takes the union of their arguments.
    static let toolArgumentNames: [String: Set<String>] = argumentNames(in: tools + communicationTools + quickChatTools + sideChatTools
                                                                            + handoffTools + localTaskTools + [legacyWaitTool, reopenGoalTool])

    static func argumentNames(in tools: [Object]) -> [String: Set<String>] {
        var names: [String: Set<String>] = [:]
        for tool in tools {
            let properties = (tool["inputSchema"] as? Object)?["properties"] as? Object ?? [:]
            names[string(tool["name"]), default: []].formUnion(properties.keys)
        }
        return names
    }

    /// The refusal for arguments `tool` doesn't take, or nil. A tool ymux doesn't know is left
    /// to the dispatch, which refuses it by name.
    static func unknownArgumentsError(tool: String, args: Object) -> String? {
        guard let known = toolArgumentNames[tool] ?? argumentNames(in: probeExtraTools)[tool] else { return nil }
        // #467: existing Codex threads keep the old signature. Accept detail without advertising it.
        let unknown = args.keys.filter { !known.contains($0) && !(tool == "ymux_update_goal" && $0 == "detail") }.sorted()
        guard !unknown.isEmpty else { return nil }
        let takes = known.isEmpty ? "It takes no arguments." : "It takes: " + known.sorted().joined(separator: ", ") + "."
        let named = (unknown.count == 1 ? "argument named " : "arguments named ") + unknown.joined(separator: ", ")
        return "\(tool) has no \(named), so nothing was done. \(takes) Call it again with only those."
    }
}
