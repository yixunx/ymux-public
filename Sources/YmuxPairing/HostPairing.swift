import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import YmuxProtocol

// YmuxPairing: how a phone reaches a Mac host (docs/host-api.md, "Phone access"). The iPhone
// app and the Mac's phone listener (YmuxPhone) use it; a build without phone access (#310)
// has neither, so it's apart from YmuxProtocol, which remote hosts use too. Foundation only.

/// What a phone needs to reach a Mac host: where it listens and the secret that
/// lets it in. The Mac shows it as a QR code and a `ymux://pair?…` link
/// (docs/host-api.md, "Phone access").
public struct HostPairing: Codable, Sendable, Equatable {
    public static let linkVersion = 1
    /// The host's display name.
    public var name: String
    /// The MagicDNS name, when Tailscale reports one; tried first.
    public var dnsName: String?
    /// The host's Tailscale IP, tried after the name.
    public var address: String
    public var port: Int
    /// 256 random bits, base64url.
    public var token: String
    public var hostID: String

    public init(name: String, dnsName: String?, address: String, port: Int, token: String, hostID: String) {
        self.name = name; self.dnsName = dnsName; self.address = address; self.port = port; self.token = token; self.hostID = hostID
    }

    public var link: URL {
        var c = URLComponents(); c.scheme = "ymux"; c.host = "pair"
        c.queryItems = [URLQueryItem(name: "v", value: String(Self.linkVersion)), URLQueryItem(name: "name", value: name)]
            + (dnsName.map { [URLQueryItem(name: "dns", value: $0)] } ?? [])
            + [URLQueryItem(name: "ip", value: address), URLQueryItem(name: "port", value: String(port)),
               URLQueryItem(name: "token", value: token), URLQueryItem(name: "hostID", value: hostID)]
        return c.url!
    }

    /// Reads a pairing link, or nil when it isn't one this version understands.
    public init?(link: URL) {
        guard link.scheme == "ymux", link.host == "pair", let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        guard value("v") == String(Self.linkVersion), let address = value("ip"), let port = value("port").flatMap(Int.init), (1...65535).contains(port),
              let token = value("token"), token.count >= 32, let hostID = value("hostID") else { return nil }
        self.init(name: value("name") ?? address, dnsName: value("dns"), address: address, port: port, token: token, hostID: hostID)
    }
    public init?(link text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(link: url)
    }

    /// WebSocket addresses to try, in order.
    public var endpoints: [URL] {
        ([dnsName].compactMap { $0 } + [address]).compactMap { host in
            let bracketed = host.contains(":") ? "[\(host)]" : host
            return URL(string: "ws://\(bracketed):\(port)/ymux")
        }
    }

    /// A new random token: 32 bytes from the system generator, base64url without padding.
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// The first message on a phone connection, before any host API traffic: the
/// client sends `{"auth": token, "device": name}` and the host answers
/// `{"auth": "ok", "hostID": …}` or `{"auth": "denied"}` and closes.
public struct HostAuth: Codable, Sendable, Equatable {
    public var auth: String
    public var device: String?
    public var hostID: String?
    public init(auth: String, device: String? = nil, hostID: String? = nil) { self.auth = auth; self.device = device; self.hostID = hostID }
    public static let ok = "ok", denied = "denied"
}

/// A host API connection over a WebSocket (one message per text frame), opened
/// with the phone handshake. Uses URLSession, so it works on iOS and macOS.
public final class WebSocketHostConnection: HostConnection, @unchecked Sendable {
    /// `unreachable` says, for each address tried, why it failed ("100.64.0.1: blocked by App
    /// Transport Security (-1022)"), so the app can show why it's offline.
    public enum Failure: Error, Equatable { case denied, unreachable(String) }
    private let task: URLSessionWebSocketTask
    private let session: URLSession

    private init(task: URLSessionWebSocketTask, session: URLSession) { self.task = task; self.session = session }

    /// Connects to the first endpoint that answers and authenticates with `token`.
    public static func open(_ pairing: HostPairing, device: String, timeout: TimeInterval = 8) async throws -> WebSocketHostConnection {
        var reasons: [String] = []
        for url in pairing.endpoints {
            do { return try await open(url, token: pairing.token, device: device, timeout: timeout) }
            catch Failure.denied { throw Failure.denied }
            catch Failure.unreachable(let reason) { reasons.append("\(url.host ?? url.absoluteString): \(reason)") }
            catch { reasons.append("\(url.host ?? url.absoluteString): \(describe(error))") }
        }
        throw Failure.unreachable(reasons.isEmpty ? "No address to try" : reasons.joined(separator: "; "))
    }

    /// A connection error in plain words, with its code for diagnosis.
    public static func describe(_ error: Error) -> String {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return ns.localizedDescription }
        let reason: String
        switch ns.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: reason = "can't resolve the name"
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: reason = "blocked by App Transport Security"
        case NSURLErrorCannotConnectToHost: reason = "connection refused (is Phone on, on that port?)"
        case NSURLErrorTimedOut: reason = "timed out"
        case NSURLErrorNotConnectedToInternet: reason = "no network"
        case NSURLErrorNetworkConnectionLost: reason = "the connection dropped"
        default: reason = ns.localizedDescription
        }
        return "\(reason) (\(ns.code))"
    }

    public static func open(_ url: URL, token: String, device: String, timeout: TimeInterval = 8) async throws -> WebSocketHostConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        #if canImport(Darwin)
        configuration.waitsForConnectivity = false  // read-only in swift-corelibs-foundation
        #endif
        let session = URLSession(configuration: configuration)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024 * 1024
        task.resume()
        let connection = WebSocketHostConnection(task: task, session: session)
        let hello = String(decoding: try JSONEncoder().encode(HostAuth(auth: token, device: device)), as: UTF8.self)
        do {
            try await task.send(.string(hello))
            let reply = try await withThrowingTaskGroup(of: String?.self) { group in
                group.addTask { await connection.receive() }
                group.addTask { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); return nil }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            guard let reply, let auth = try? JSONDecoder().decode(HostAuth.self, from: Data(reply.utf8)) else {
                // `receive` hides why the socket closed; the task keeps it.
                throw task.error.map { Failure.unreachable(describe($0)) } ?? Failure.unreachable("no answer")
            }
            guard auth.auth == HostAuth.ok else { throw Failure.denied }
            return connection
        } catch {
            connection.close()
            if let failure = error as? Failure { throw failure }
            throw Failure.unreachable(describe(error))
        }
    }

    public func send(_ line: String) { task.send(.string(line)) { _ in } }
    public func receive() async -> String? {
        do {
            switch try await task.receive() {
            case .string(let text): return text
            case .data(let data): return String(decoding: data, as: UTF8.self)
            @unknown default: return nil
            }
        } catch { return nil }
    }
    public func close() { task.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
}
