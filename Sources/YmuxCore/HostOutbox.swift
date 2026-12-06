import Foundation
import YmuxProtocol

/// Encodes a connection's outgoing messages in the order they're queued, on its own
/// serial queue, so JSON encoding stays off the main actor and responses and events
/// keep the order the host produced them in.
final class HostOutbox: @unchecked Sendable {
    let connection: HostConnection
    private let queue = DispatchQueue(label: "ymux.host-outbox", qos: .userInitiated)
    private let encoder = HostJSON.encoder()  // used only on `queue`
    init(_ connection: HostConnection) { self.connection = connection }
    func enqueue<Message: Encodable & Sendable>(_ message: Message) {
        queue.async { [encoder, connection] in
            guard let data = try? encoder.encode(message), let line = String(data: data, encoding: .utf8) else { return }
            connection.send(line)
        }
    }
    /// Waits until everything queued so far has been sent; for tests and benchmarks.
    func drain() async { await withCheckedContinuation { c in queue.async { c.resume() } } }
}
