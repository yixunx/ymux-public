import Foundation
import Network
import YmuxPairing
import YmuxProtocol

/// The WebSocket listener the iPhone app connects to (docs/host-api.md, "Phone
/// access"). It listens only on the addresses it's given (this Mac's Tailscale
/// addresses, or loopback for the fixture host), never on every interface.
///
/// - Each connection's first text frame must be `HostAuth` with the pairing token,
///   within `authDeadline`; the token is compared in constant time. Anything else
///   gets `{"auth":"denied"}` and is closed.
/// - Failures are counted per remote address: after `failuresBeforeBan` in
///   `failureWindow`, that address is refused at once for `banDuration`. At most
///   `pendingLimit` connections may be waiting to authenticate and
///   `connectionLimit` may be authenticated.
/// - Everything runs on the listener's own serial queue; an authenticated
///   connection is handed to `onConnection` as a `HostConnection`, whose lines
///   `HostService` reads off the main actor.
public final class PhoneListener: @unchecked Sendable {
    public static let authDeadline: TimeInterval = 5
    public static let failuresBeforeBan = 5
    public static let failureWindow: TimeInterval = 600
    public static let banDuration: TimeInterval = 600
    public static let pendingLimit = 4
    public static let connectionLimit = 8
    static let messageLimit = 16 * 1024 * 1024

    /// `ready` comes once every address accepts connections, with the port they use.
    /// `attempt` reports every connection that reached the listener, with what became of it.
    public enum Event: Sendable { case ready(port: UInt16), failed(String), authenticated(device: String?), denied(remote: String), closed
        case attempt(remote: String, outcome: String) }

    private let queue = DispatchQueue(label: "ymux.phone-listener", qos: .userInitiated)
    private var listeners: [NWListener] = []
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var authenticated: [ObjectIdentifier: PhoneConnection] = [:]
    private var failures: [String: [Date]] = [:]
    private var bannedUntil: [String: Date] = [:]
    private var token: [UInt8]
    private let hostID: String
    private let onConnection: @Sendable (HostConnection, String?) -> Void
    private let onEvent: @Sendable (Event) -> Void

    public init(token: String, hostID: String, onConnection: @escaping @Sendable (HostConnection, String?) -> Void, onEvent: @escaping @Sendable (Event) -> Void) {
        self.token = Array(token.utf8); self.hostID = hostID; self.onConnection = onConnection; self.onEvent = onEvent
    }

    /// Starts one listener per address on `port`. Throws when a listener can't be created.
    /// Port 0 picks a free port (one address only; for tests and the fixture host).
    /// Connections are accepted once `onEvent(.ready)` reports it, not before.
    public func start(hosts: [String], port: UInt16) throws {
        guard !hosts.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port), port != 0 || hosts.count == 1 else { throw ListenerError.noAddress }
        var made: [NWListener] = []
        for host in hosts {
            let websocket = NWProtocolWebSocket.Options()
            websocket.autoReplyPing = true; websocket.maximumMessageSize = Self.messageLimit
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.listenerReady()
                case .failed(let error): self?.onEvent(.failed(Self.failureMessage(error, host: host, port: port)))
                default: break
                }
            }
            made.append(listener)
        }
        queue.sync { listeners = made }
        for listener in made { listener.start(queue: queue) }
    }
    /// What Settings shows when a listener can't start. A port another app holds is the
    /// usual case: another ymux (production or Dev) with Phone on.
    static func failureMessage(_ error: NWError, host: String, port: UInt16) -> String {
        if case .posix(.EADDRINUSE) = error {
            return "Port \(port) is already in use, probably by another ymux (production or Dev) with Phone turned on. Turn Phone off there, or quit it."
        }
        return "Can't listen on \(host.contains(":") ? "[\(host)]" : host):\(port): \(error.localizedDescription)"
    }
    private var readyCount = 0
    /// On `queue`: one more listener is ready; report when all are.
    private func listenerReady() {
        readyCount += 1
        guard readyCount == listeners.count, let port = listeners.first?.port?.rawValue else { return }
        onEvent(.ready(port: port))
    }
    public enum ListenerError: Error, LocalizedError {
        case noAddress
        public var errorDescription: String? { "There's no address to listen on" }
    }

    /// Stops listening and closes every connection.
    public func stop() {
        queue.sync {
            for listener in listeners { listener.cancel() }
            listeners = []
            dropConnections()
        }
    }
    /// A new token (after "Reset pairing"): connections made with the old one are closed.
    public func rotate(token: String) {
        queue.sync { self.token = Array(token.utf8); dropConnections() }
    }
    private func dropConnections() {
        for c in pending.values { c.cancel() }
        for c in authenticated.values { c.close() }
        pending = [:]; authenticated = [:]
    }
    public var connectionCount: Int { queue.sync { authenticated.count } }

    // MARK: Accepting

    private static func remote(_ connection: NWConnection) -> String {
        if case .hostPort(let host, _) = connection.endpoint { return "\(host)" }
        return "\(connection.endpoint)"
    }

    private func accept(_ connection: NWConnection) {
        let remote = Self.remote(connection), now = Date()
        if let until = bannedUntil[remote], until > now { connection.cancel(); onEvent(.attempt(remote: remote, outcome: "refused: too many failed attempts")); return }
        guard pending.count < Self.pendingLimit, authenticated.count < Self.connectionLimit else {
            connection.cancel(); onEvent(.attempt(remote: remote, outcome: "refused: too many connections")); return
        }
        let key = ObjectIdentifier(connection)
        pending[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.awaitAuth(connection, remote: remote)
            case .failed, .cancelled: self?.pending[key] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.authDeadline) { [weak self] in
            guard let self, self.pending[key] != nil else { return }
            self.deny(connection, remote: remote, outcome: "no pairing code within \(Int(Self.authDeadline)) s")
        }
    }

    private func awaitAuth(_ connection: NWConnection, remote: String) {
        connection.receiveMessage { [weak self] data, context, complete, error in
            guard let self, self.pending[ObjectIdentifier(connection)] != nil else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, complete, metadata?.opcode == .text, let data, data.count <= 4096,
                  let auth = try? JSONDecoder().decode(HostAuth.self, from: data), Self.equal(Array(auth.auth.utf8), self.token) else {
                self.deny(connection, remote: remote, outcome: "wrong pairing code"); return
            }
            self.pending[ObjectIdentifier(connection)] = nil
            self.failures[remote] = nil
            let phone = PhoneConnection(connection, queue: self.queue) { [weak self] closed in
                self?.authenticated[ObjectIdentifier(closed)] = nil
                self?.onEvent(.closed)
            }
            self.authenticated[ObjectIdentifier(phone)] = phone
            phone.sendRaw(HostAuth(auth: HostAuth.ok, hostID: self.hostID))
            phone.startReceiving()
            self.onEvent(.authenticated(device: auth.device))
            self.onEvent(.attempt(remote: remote, outcome: "connected" + (auth.device.map { " (\($0))" } ?? "")))
            self.onConnection(phone, auth.device)
        }
    }

    private func deny(_ connection: NWConnection, remote: String, outcome: String) {
        pending[ObjectIdentifier(connection)] = nil
        let now = Date()
        var recent = (failures[remote] ?? []).filter { now.timeIntervalSince($0) < Self.failureWindow }
        recent.append(now); failures[remote] = recent
        if recent.count >= Self.failuresBeforeBan { bannedUntil[remote] = now.addingTimeInterval(Self.banDuration); failures[remote] = nil }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "ymux-auth", metadata: [metadata])
        let body = (try? JSONEncoder().encode(HostAuth(auth: HostAuth.denied))) ?? Data()
        connection.send(content: body, contentContext: context, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        onEvent(.denied(remote: remote))
        onEvent(.attempt(remote: remote, outcome: outcome))
    }

    /// Compares every byte, so the time taken doesn't depend on where they differ.
    static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var difference = UInt8(truncatingIfNeeded: a.count ^ b.count)
        for i in 0..<max(a.count, b.count) { difference |= (i < a.count ? a[i] : 0) ^ (i < b.count ? b[i] : 0) }
        return difference == 0
    }
}

/// An authenticated phone connection as a `HostConnection`: one line per text frame.
final class PhoneConnection: HostConnection, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var lines: [String] = []
    private var waiting: CheckedContinuation<String?, Never>?
    private var done = false
    private let onClose: (PhoneConnection) -> Void

    init(_ connection: NWConnection, queue: DispatchQueue, onClose: @escaping (PhoneConnection) -> Void) {
        self.connection = connection; self.queue = queue; self.onClose = onClose
        connection.stateUpdateHandler = { [weak self] state in
            switch state { case .failed, .cancelled: self?.finish(); default: break }
        }
    }

    func sendRaw<T: Encodable>(_ value: T) { if let data = try? JSONEncoder().encode(value) { send(String(decoding: data, as: UTF8.self)) } }

    func send(_ line: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "ymux-host", metadata: [metadata])
        connection.send(content: Data(line.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func startReceiving() {
        connection.receiveMessage { [weak self] data, context, complete, error in
            guard let self else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || metadata?.opcode == .close { self.close(); return }
            if let data, complete, metadata?.opcode == .text, data.count <= PhoneListener.messageLimit { self.deliver(String(decoding: data, as: UTF8.self)) }
            self.startReceiving()
        }
    }
    private func deliver(_ line: String) {
        let continuation: CheckedContinuation<String?, Never>? = lock.withLock {
            if let w = waiting { waiting = nil; return w }
            lines.append(line); return nil
        }
        continuation?.resume(returning: line)
    }
    func receive() async -> String? {
        await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            let ready: String?? = lock.withLock {
                if !lines.isEmpty { return .some(lines.removeFirst()) }
                if done { return .some(nil) }
                waiting = c; return .none
            }
            if let ready { c.resume(returning: ready) }
        }
    }
    func close() { connection.cancel(); finish() }
    private func finish() {
        let (continuation, first): (CheckedContinuation<String?, Never>?, Bool) = lock.withLock {
            let first = !done; done = true
            let w = waiting; waiting = nil; return (w, first)
        }
        continuation?.resume(returning: nil)
        if first { queue.async { [self] in onClose(self) } }
    }
}
