import Foundation
import YmuxProtocol

/// agy replays the conversation through ACP but records step times only in its local log.
/// Retain small matching keys, never tool output or the full transcript.
struct AgyTranscriptTimes: Sendable {
    struct Call: Hashable, Sendable {
        let name: String
        private let arguments: Int

        init(name: String, args: Object) {
            self.name = name
            // Both keys live in this process. Normalize dictionary order before hashing.
            let data = try? JSONSerialization.data(withJSONObject: args, options: .sortedKeys)
            var hasher = Hasher()
            data?.withUnsafeBytes { hasher.combine(bytes: $0) }
            arguments = hasher.finalize()
        }
    }

    struct Replay {
        var messages: [String: String] = [:]
        var tools: [(id: String, call: Call)] = []
        var users: [(id: String, prefix: String)] = []

        mutating func user(_ id: String, text: String) {
            if users.last?.id == id {
                let i = users.count - 1
                users[i].prefix += text.prefix(max(0, 512 - users[i].prefix.count))
            } else {
                users.append((id, String(text.prefix(512))))
            }
        }
    }

    private var steps: [String: Date] = [:]
    private var calls: [Call: [Date?]] = [:]
    private var users: [(prefix: String, date: Date?)] = []

    private struct Step: Decodable {
        struct Tool: Decodable {
            let name: String
            let args: [String: HostAPI.JSONValue]?
        }
        let step_index: Int
        let created_at: String?
        let type: String
        let source: String?
        let tool_calls: [Tool]?
    }
    private struct Prompt: Decodable { let content: String }

    static func read(brainDir: URL, conversationID: String) -> Self {
        guard !conversationID.isEmpty, ![".", ".."].contains(conversationID), !conversationID.contains("/") else { return Self() }
        let url = brainDir.appendingPathComponent(conversationID)
            .appendingPathComponent(".system_generated/logs/transcript_full.jsonl")
        guard let file = try? FileHandle(forReadingFrom: url) else { return Self() }
        defer { try? file.close() }

        var result = Self()
        let decoder = JSONDecoder()
        let seconds = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var pending: ArraySlice<Call> = []
        func discardBatch() {
            // Keep a placeholder for each missing execution. A later identical call
            // must never donate its timestamp to an earlier incomplete batch.
            for call in pending { result.calls[call, default: []].append(nil) }
            pending = []
        }
        func consume(_ line: Data) {
            guard !line.isEmpty else { return }
            guard let step = try? decoder.decode(Step.self, from: line) else {
                // Losing an execution step makes the rest of this batch ambiguous.
                discardBatch()
                return
            }
            let time = step.created_at.flatMap { seconds.date(from: $0) ?? fractional.date(from: $0) }
            switch step.type {
            case "USER_INPUT":
                if let prompt = try? decoder.decode(Prompt.self, from: line) {
                    result.users.append((String(prompt.content.prefix(2048)), time))
                }
            case "PLANNER_RESPONSE":
                result.steps["step-\(step.step_index)"] = time
                // Parallel calls are declared together. Subsequent MODEL steps carry
                // the execution times, in declaration order, without names or IDs.
                discardBatch()
                pending = (step.tool_calls ?? []).map {
                    Call(name: $0.name, args: $0.args?.mapValues(\.any) ?? [:])
                }[...]
            default:
                if step.source == "MODEL", let call = pending.popFirst() {
                    result.calls[call, default: []].append(time)
                }
            }
        }

        do {
            var line = Data()
            while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty {
                var start = chunk.startIndex
                while let end = chunk[start...].firstIndex(of: 10) {
                    line.append(chunk[start..<end])
                    consume(line)
                    line = Data()
                    start = end + 1
                }
                line.append(chunk[start...])
            }
            consume(line)
        } catch { return Self() }
        return result
    }

    /// Consume occurrences even for live hits and rows evicted by the 400-item window.
    func restore(_ items: inout [AgentFeedItem], replay: Replay, previous: [AgentFeedItem]) {
        var dates = replay.messages.compactMapValues { steps[$0] }
        var offsets: [Call: Int] = [:]
        for (id, call) in replay.tools {
            let i = offsets[call, default: 0]
            guard let queue = calls[call], i < queue.count else { continue }
            dates[id] = queue[i]
            offsets[call] = i + 1
        }
        var remaining = users[...]
        for (id, text) in replay.users where !text.isEmpty {
            guard let i = remaining.firstIndex(where: {
                !$0.prefix.isEmpty && ($0.prefix.contains(text) || text.contains($0.prefix))
            }) else { continue }
            dates[id] = remaining[i].date
            remaining = remaining[(i + 1)...]
        }
        let live = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for i in items.indices {
            let id = items[i].id
            if let old = live[id], old.kind == items[i].kind {
                if old.hasKnownTimestamp {
                    items[i].timestamp = old.timestamp
                    items[i].timestampKnown = true
                }
                items[i].durationMs = old.durationMs ?? items[i].durationMs
                items[i].completedAt = old.completedAt ?? items[i].completedAt
            }
            if !items[i].hasKnownTimestamp, let date = dates[id] {
                items[i].timestamp = date
                items[i].timestampKnown = true
            }
        }
    }
}
