import Foundation
import Darwin

/// Stand-ins for the Claude plugins of many running agents (#485): each one sends
/// `POST /<session>/poll` with its binding every `interval`, on a new TCP connection each
/// time, as the plugin ymux generates does, and now and then an MCP tool call. They run on
/// their own threads, so what they cost the app is only what its listener and handlers do.
public final class FakePlugins: @unchecked Sendable {
    public struct Plugin: Sendable {
        public var session: String
        public var binding: String
        public var thread: String
        public init(session: String, binding: String, thread: String) { self.session = session; self.binding = binding; self.thread = thread }
    }
    private let port: UInt16
    private let token: String
    private let plugins: [Plugin]
    private let interval: TimeInterval
    private let toolEvery: TimeInterval
    private let lock = NSLock()
    private var stopped = false
    private var threads: [Thread] = []
    private var _requests = 0, _failures = 0
    private var _latencies: [Double] = []
    /// Requests answered, requests that failed, and each answer's round trip in seconds.
    public var stats: (requests: Int, failures: Int, latencies: [Double]) { lock.withLock { (_requests, _failures, _latencies) } }

    /// `endpoint` is `http://127.0.0.1:<port>`. `toolEvery` (seconds, 0 for none) is how often
    /// each plugin also calls `ymux_read_inbox` through `tool`.
    public init(endpoint: String, token: String, plugins: [Plugin], interval: TimeInterval = 0.4, toolEvery: TimeInterval = 0) {
        port = UInt16(endpoint.split(separator: ":").last.flatMap { Int($0) } ?? 0)
        self.token = token; self.plugins = plugins; self.interval = interval; self.toolEvery = toolEvery
    }

    public func start() {
        for (n, plugin) in plugins.enumerated() {
            let thread = Thread { [self] in run(plugin, offset: Double(n) / Double(max(1, plugins.count)) * interval) }
            thread.qualityOfService = .userInitiated
            threads.append(thread); thread.start()
        }
    }
    public func stop() { lock.withLock { stopped = true } }
    public func reset() { lock.withLock { _requests = 0; _failures = 0; _latencies = [] } }

    private func run(_ plugin: Plugin, offset: TimeInterval) {
        Thread.sleep(forTimeInterval: offset)
        var lastTool = Date()
        while !lock.withLock({ stopped }) {
            let began = ProcessInfo.processInfo.systemUptime
            var ok = post(plugin.session, "poll", ["binding": plugin.binding, "threadId": plugin.thread, "idle": true])
            if toolEvery > 0, Date().timeIntervalSince(lastTool) >= toolEvery {
                lastTool = Date()
                ok = post(plugin.session, "tool", ["binding": plugin.binding, "threadId": plugin.thread, "id": UUID().uuidString, "name": "ymux_read_inbox", "arguments": [String: Any]()]) && ok
            }
            let took = ProcessInfo.processInfo.systemUptime - began
            lock.withLock {
                if ok { _requests += 1; _latencies.append(took); if _latencies.count > 200_000 { _latencies.removeFirst(100_000) } } else { _failures += 1 }
            }
            Thread.sleep(forTimeInterval: max(0.01, interval - took))
        }
    }

    /// One request on its own connection, as the plugin sends it; whether an answer came.
    private func post(_ session: String, _ operation: String, _ body: [String: Any]) -> Bool {
        guard let json = try? JSONSerialization.data(withJSONObject: body) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard connected == 0 else { return false }
        var request = Data("POST /\(session)/\(operation) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n".utf8)
        request.append(json)
        let sent = request.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == request.count else { return false }
        var response = Data(), chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            response.append(contentsOf: chunk[0..<n])
        }
        return response.starts(with: Data("HTTP/1.1 200".utf8))
    }
}

/// Measures how long the main thread takes to start work queued for it, from another thread
/// every `interval`: the same thing an accessibility request or a key press waits for (#485).
public final class MainThreadPing: @unchecked Sendable {
    private let interval: TimeInterval
    private let lock = NSLock()
    private var stopped = false
    private var _waits: [(at: Double, wait: Double)] = []
    public init(interval: TimeInterval = 0.01) { self.interval = interval }
    public func start() {
        let thread = Thread { [self] in
            while !lock.withLock({ stopped }) {
                let sent = ProcessInfo.processInfo.systemUptime
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { [self] in
                    let now = ProcessInfo.processInfo.systemUptime
                    lock.withLock { _waits.append((sent, now - sent)) }
                    done.signal()
                }
                done.wait()
                Thread.sleep(forTimeInterval: interval)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }
    public func stop() { lock.withLock { stopped = true } }
    /// The waits since the last call (start time, wait), in seconds.
    public func take() -> [(at: Double, wait: Double)] { lock.withLock { defer { _waits = [] }; return _waits } }

    /// "p50 … max" and counts over thresholds, in milliseconds.
    public static func summary(_ waits: [Double]) -> String {
        let q = waits.map { $0 * 1000 }.sorted()
        func pct(_ p: Double) -> Double { q.isEmpty ? 0 : q[min(q.count - 1, Int(Double(q.count) * p))] }
        func over(_ ms: Double) -> Int { q.filter { $0 >= ms }.count }
        return String(format: "n=%d p50=%.1f p99=%.1f p99.9=%.1f max=%.1f ms; >=16:%d >=50:%d >=100:%d >=150:%d >=250:%d",
                      q.count, pct(0.5), pct(0.99), pct(0.999), pct(1), over(16), over(50), over(100), over(150), over(250))
    }
}
