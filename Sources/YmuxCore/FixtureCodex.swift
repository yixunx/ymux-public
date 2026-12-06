import Foundation

/// A stand-in Codex app-server for disposable fixtures (`ymux-probe --phone-fixture`), so
/// an agent there can take a message and answer without a model or anyone's account:
/// each turn answers with `answer(text)` after `delay`. It answers only what ymux asks of
/// a connected host (threads, turns, steering, interruption) and nothing else.
@MainActor extension Coordinator {
    public func connectFixtureCodex(delay: TimeInterval = 1.5, answer: @escaping @Sendable (String) -> String) async throws {
        client.openSocket = { _ in FixtureCodexSocket(delay: delay, answer: answer) }
        try await client.connect(endpoint: "ws://127.0.0.1:1/fixture", token: "fixture")
    }
}

final class FixtureCodexSocket: RPCSocket, @unchecked Sendable {
    private let delay: TimeInterval
    private let answer: @Sendable (String) -> String
    private let lock = NSLock()
    private var outgoing: [Data] = []
    private var waiting: CheckedContinuation<Data, Error>?
    private var closed = false
    /// The turn running on each thread, and what it was asked so far.
    private var turns: [String: (id: String, text: String)] = [:]
    init(delay: TimeInterval, answer: @escaping @Sendable (String) -> String) { self.delay = delay; self.answer = answer }

    func send(_ text: String) async throws {
        guard let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let id = body["id"], let method = body["method"] as? String else { return }
        let params = body["params"] as? [String: Any] ?? [:]
        let thread = params["threadId"] as? String ?? ""
        let input = ((params["input"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        switch method {
        case "thread/start":
            reply(id, ["thread": ["id": UUID().uuidString.lowercased(), "status": ["type": "idle"], "turns": []]])
        case "thread/resume", "thread/read":
            reply(id, ["thread": ["id": thread, "status": ["type": "idle"], "turns": []]])
        case "turn/start":
            let turn = UUID().uuidString.lowercased()
            lock.withLock { turns[thread] = (turn, input) }
            reply(id, ["turn": ["id": turn, "status": "inProgress", "items": []]])
            push("turn/started", ["threadId": thread, "turn": ["id": turn]])
            Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: UInt64(self.delay * 1_000_000_000))
                self.finish(thread, turn: turn, status: "completed")
            }
        case "turn/steer":
            lock.withLock { if let current = turns[thread] { turns[thread] = (current.id, input) } }
            reply(id, [:])
        case "turn/interrupt":
            reply(id, [:])
            if let turn = lock.withLock({ turns[thread]?.id }) { finish(thread, turn: turn, status: "interrupted") }
        default:
            reply(id, [:])
        }
    }
    private func finish(_ thread: String, turn: String, status: String) {
        guard let asked = lock.withLock({ () -> String? in
            guard turns[thread]?.id == turn else { return nil }
            return turns.removeValue(forKey: thread)?.text
        }) else { return }
        let items: [[String: Any]] = status == "completed" ? [["type": "agentMessage", "id": UUID().uuidString, "text": answer(asked)]] : []
        for item in items { push("item/completed", ["threadId": thread, "turnId": turn, "item": item]) }
        push("turn/completed", ["threadId": thread, "turn": ["id": turn, "status": status, "items": items]])
    }
    private func reply(_ id: Any, _ result: [String: Any]) { deliver(["id": id, "result": result]) }
    private func push(_ method: String, _ params: [String: Any]) { deliver(["method": method, "params": params]) }
    private func deliver(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        let continuation = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            if let waiting { self.waiting = nil; return waiting }
            outgoing.append(data); return nil
        }
        continuation?.resume(returning: data)
    }
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let ready = lock.withLock { () -> Result<Data, Error>? in
                if closed { return .failure(YmuxError.message("The fixture host closed")) }
                if !outgoing.isEmpty { return .success(outgoing.removeFirst()) }
                waiting = continuation; return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
    func close() {
        let continuation = lock.withLock { () -> CheckedContinuation<Data, Error>? in closed = true; defer { waiting = nil }; return waiting }
        continuation?.resume(throwing: YmuxError.message("The fixture host closed"))
    }
}
