import Foundation
import YmuxProtocol

/// The feeds clients follow, and at which revision each item last changed, so that a client gets what changed
/// instead of the whole conversation: a long one is about 1 MB and changes many times a second while text streams.
@MainActor final class HostFeedLog {
    private struct Entry {
        /// Names this history of revisions. A feed that starts over, or another host process, has another one.
        let stream = UUID().uuidString
        var state: AgentFeedState
        var changed: [String: Int]
        init(_ state: AgentFeedState) { self.state = state; changed = Dictionary(state.items.map { ($0.id, state.revision) }, uniquingKeysWith: { a, _ in a }) }
    }
    private var entries: [String: Entry] = [:]

    /// The feed changed. What a client that has the previous revision needs to know.
    func note(_ id: String, _ state: AgentFeedState) -> HostAPI.SessionFeedSnapshot {
        guard var entry = entries[id], state.revision > entry.state.revision, let dropped = Self.dropped(entry.state.items, state.items) else {
            entries[id] = Entry(state)
            return whole(id, state)
        }
        let before = entry.state, kept = before.items.count - dropped
        var changes: [AgentFeedItem] = []
        for (at, item) in state.items.enumerated() where at >= kept || before.items[dropped + at] != item { changes.append(item); entry.changed[item.id] = state.revision }
        for item in before.items.prefix(dropped) { entry.changed[item.id] = nil }
        entry.state = state; entries[id] = entry
        var snapshot = HostAPI.SessionFeedSnapshot(sessionID: id, revision: state.revision, items: changes, steps: state.steps.isEmpty ? nil : state.steps, activeStatus: state.activeStatus)
        snapshot.base = before.revision; snapshot.first = state.items.first?.id; snapshot.stream = entry.stream
        return snapshot
    }
    func whole(_ id: String, _ state: AgentFeedState) -> HostAPI.SessionFeedSnapshot {
        if entries[id]?.state != state { entries[id] = Entry(state) }
        var snapshot = HostAPI.SessionFeedSnapshot(sessionID: id, revision: state.revision, items: state.items, steps: state.steps.isEmpty ? nil : state.steps, activeStatus: state.activeStatus)
        snapshot.stream = entries[id]?.stream
        return snapshot
    }
    /// The last `window` items for a client that has `revision` of `stream`, or all of them for one that has nothing usable.
    func recent(_ id: String, _ state: AgentFeedState, window: Int, stream: String?, after revision: Int?) -> HostAPI.SessionFeedSnapshot {
        var snapshot = whole(id, state)
        let shown = Array(state.items.suffix(window))
        snapshot.items = shown; snapshot.first = shown.first?.id
        snapshot.earlier = state.items.count > shown.count ? state.items.count - shown.count : nil
        guard let revision, let entry = entries[id], stream == entry.stream, revision <= state.revision else { return snapshot }
        snapshot.base = revision
        snapshot.items = shown.filter { (entry.changed[$0.id] ?? .max) > revision }
        return snapshot
    }
    /// How many items went from the front, when that and new or changed items are all that's different.
    private static func dropped(_ old: [AgentFeedItem], _ new: [AgentFeedItem]) -> Int? {
        guard let first = new.first, let start = old.firstIndex(where: { $0.id == first.id }), old.count - start <= new.count else { return nil }
        guard zip(old[start...], new).allSatisfy({ $0.id == $1.id }) else { return nil }
        // One that went from the front and is at the end again moved.
        let gone = Set(old[..<start].map(\.id))
        return gone.isEmpty || !new.dropFirst(old.count - start).contains { gone.contains($0.id) } ? start : nil
    }
}

extension AgentFeedItem {
    /// Enough to follow the conversation on a phone; the Mac has the rest.
    func compacted() -> AgentFeedItem {
        func cut(_ text: String?, _ limit: Int) -> String? { text.map { $0.count <= limit ? $0 : $0.prefix(limit) + "…" } }
        var item = self
        item.text = cut(text, kind == .thought ? 2000 : 12_000) ?? ""
        item.subtitle = cut(subtitle, 500); item.arguments = cut(arguments, 1000)
        item.diffOld = cut(diffOld, 3000); item.diffNew = cut(diffNew, 3000)
        if let output, output.count > 1500 { item.output = cut(output, 1500); item.outputTruncated = true; item.outputTotalChars = outputTotalChars ?? output.count }
        return item
    }
}
