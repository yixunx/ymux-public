import Foundation

/// One end of a host API connection that carries lines of text: SSH stdio, a
/// WebSocket's text frames, or `MemoryPipe` in tests. `send` must not block and
/// may be called from any thread; lines arrive in order unless the transport loses them.
public protocol HostConnection: AnyObject, Sendable {
    func send(_ line: String)
    /// The next line, or nil once the connection is closed.
    func receive() async -> String?
    func close()
}

/// An in-memory pair of connected `HostConnection`s whose transport can lose, delay,
/// repeat, reorder and cut lines, to test the protocol over a bad network.
public final class MemoryPipe: @unchecked Sendable {
    /// What happens to one line on its way.
    public enum Fault: Sendable {
        case deliver, drop, duplicate
        case delay(TimeInterval)
        /// Held back and delivered after the next line, so the two arrive swapped.
        case holdForNext
        /// The connection breaks before this line arrives.
        case cut
    }
    /// Decides each line's fate; `index` counts lines in that direction from 0.
    public typealias Policy = @Sendable (_ line: String, _ index: Int) -> Fault

    public final class End: HostConnection, @unchecked Sendable {
        fileprivate weak var pipe: MemoryPipe?
        fileprivate let side: Int
        fileprivate init(side: Int) { self.side = side }
        public func send(_ line: String) { pipe?.transmit(line, from: side) }
        public func receive() async -> String? { await pipe?.next(for: side) }
        public func close() { pipe?.cut() }
    }

    public let host: End, client: End
    private let lock = NSLock()
    private var inbox: [[String]] = [[], []]
    private var waiting: [CheckedContinuation<String?, Never>?] = [nil, nil]
    private var held: [String?] = [nil, nil]
    private var counts = [0, 0]
    private var closed = false
    /// Policies for lines toward the host and toward the client.
    private var policies: [Policy?]

    public init(toHost: Policy? = nil, toClient: Policy? = nil) {
        host = End(side: 0); client = End(side: 1); policies = [toHost, toClient]
        host.pipe = self; client.pipe = self
    }
    public var isClosed: Bool { lock.withLock { closed } }
    public func setPolicy(toHost: Policy?, toClient: Policy?) { lock.withLock { policies = [toHost, toClient] } }

    /// `side` sends; the line goes to the other side.
    fileprivate func transmit(_ line: String, from side: Int) {
        let target = 1 - side
        let (fault, release): (Fault, String?) = lock.withLock {
            guard !closed else { return (.drop, nil) }
            let index = counts[target]; counts[target] += 1
            let fault = policies[target]?(line, index) ?? .deliver
            if case .holdForNext = fault { let previous = held[target]; held[target] = line; return (.drop, previous) }
            let released = held[target]; held[target] = nil
            return (fault, released)
        }
        switch fault {
        case .deliver: deliver(line, to: target); if let release { deliver(release, to: target) }
        case .drop: if let release { deliver(release, to: target) }
        case .duplicate: deliver(line, to: target); deliver(line, to: target); if let release { deliver(release, to: target) }
        case .delay(let seconds):
            if let release { deliver(release, to: target) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in self?.deliver(line, to: target) }
        case .holdForNext: break
        case .cut: cut()
        }
    }
    private func deliver(_ line: String, to side: Int) {
        let continuation: CheckedContinuation<String?, Never>? = lock.withLock {
            guard !closed else { return nil }
            if let c = waiting[side] { waiting[side] = nil; return c }
            inbox[side].append(line); return nil
        }
        continuation?.resume(returning: line)
    }
    fileprivate func next(for side: Int) async -> String? {
        await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            let ready: String?? = lock.withLock {
                if !inbox[side].isEmpty { return .some(inbox[side].removeFirst()) }
                if closed { return .some(nil) }
                waiting[side] = c; return .none
            }
            if let ready { c.resume(returning: ready) }
        }
    }
    /// Breaks the connection: both sides' `receive` return nil and later lines are lost.
    public func cut() {
        let waiters: [CheckedContinuation<String?, Never>] = lock.withLock {
            guard !closed else { return [] }
            closed = true; inbox = [[], []]
            let w = waiting.compactMap { $0 }; waiting = [nil, nil]; return w
        }
        for c in waiters { c.resume(returning: nil) }
    }
}
