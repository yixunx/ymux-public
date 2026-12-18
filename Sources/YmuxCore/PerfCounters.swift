import Foundation

/// How long main-thread work that grows with the workspace took, and how often it ran (#485),
/// for the stall probes (`ymux-probe --stall-bench`, `YMUX_PERF_STALLS`). Recording is an
/// append to a short array, cheap enough to stay on in every build.
@MainActor public final class PerfCounters {
    /// Seconds each run took, newest last, at most `limit` per name.
    public private(set) var durations: [String: [Double]] = [:]
    /// How many times each counted thing happened.
    public private(set) var counts: [String: Int] = [:]
    static let limit = 4000

    public init() {}

    /// Records one run of `name` that began at `start` (`ProcessInfo.systemUptime`).
    func record(_ name: String, since start: TimeInterval) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        durations[name, default: []].append(elapsed)
        if durations[name]!.count > Self.limit { durations[name]!.removeFirst(Self.limit / 2) }
    }
    func count(_ name: String) { counts[name, default: 0] += 1 }

    /// Everything recorded since the last call, which starts afresh.
    public func take() -> (durations: [String: [Double]], counts: [String: Int]) {
        defer { durations = [:]; counts = [:] }
        return (durations, counts)
    }
}
