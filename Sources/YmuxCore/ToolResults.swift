import Foundation

/// Saved tool results exist to answer a retried call: a call ymux handled is
/// answered from here instead of running twice, and one that was interrupted
/// reports an unknown outcome. Only recent calls can be retried, but results were
/// kept forever and outgrew everything else in the workspace (#237). The newest
/// `toolResultLimit` are kept, plus any call still pending.
@MainActor extension Coordinator {
    /// Records a call about to run; its outcome replaces "pending".
    func beginToolCall(_ call: String) {
        state.toolResults[call] = Self.pendingToolResult
        var order = state.toolResultOrder ?? []
        order.append(call)
        // This call will settle too, and then the limit holds.
        let pruned = Self.prunedToolResults(state.toolResults, order: order, limit: max(0, toolResultLimit - 1))
        state.toolResultOrder = pruned.order
        if pruned.results.count != state.toolResults.count { state.toolResults = pruned.results }
    }

    /// Results with no recorded order come from before it was kept; they count as oldest.
    func pruneSavedToolResults() {
        let ordered = Set(state.toolResultOrder ?? [])
        let order = state.toolResults.keys.filter { !ordered.contains($0) }.sorted() + (state.toolResultOrder ?? [])
        let pruned = Self.prunedToolResults(state.toolResults, order: order, limit: toolResultLimit)
        state.toolResults = pruned.results; state.toolResultOrder = pruned.order
    }

    nonisolated static let pendingToolResult = "pending"

    /// Keeps the newest `limit` settled results and every pending one; also drops order entries with no result.
    nonisolated static func prunedToolResults(_ results: [String: String], order: [String], limit: Int) -> (results: [String: String], order: [String]) {
        var results = results, kept: [String] = []
        kept.reserveCapacity(min(order.count, limit + 1))
        var excess = results.values.lazy.filter { $0 != pendingToolResult }.count - limit
        for call in order {
            guard let result = results[call] else { continue }
            if excess > 0, result != pendingToolResult { results[call] = nil; excess -= 1 } else { kept.append(call) }
        }
        return (results, kept)
    }
}
