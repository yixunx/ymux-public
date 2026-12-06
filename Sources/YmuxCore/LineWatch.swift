import Foundation

/// What a watch compares, independent of where the lines come from (#257).
///
/// Its input is a list of lines, one fact per line in a stable order. The first
/// poll's lines become the baseline. When later lines differ and then stay the
/// same for `quietPeriod` (or have differed for `maxWait`), the watch asks for one
/// wake-up with the exact lines it saw. The baseline moves to those lines only once
/// the wake-up is confirmed delivered; until then no other wake-up is asked for, and
/// changes seen meanwhile wait for the next one. A pull request watch (`PullRequestWatch`)
/// uses it that way. An issue watch (`IssueWatch`, #279) uses `observeAtOnce` instead
/// (#287): no quiet period, and a change seen while a wake-up waits asks for another.
public struct LineWatch: Codable, Equatable, Sendable {
    /// A wake-up the watch asked for: the goal review event that carries it and the lines it reported.
    public struct Wake: Codable, Equatable, Sendable {
        public var eventID: String
        public var lines: [String]
        public var observedAt: Date
    }
    public enum Status: Equatable, Sendable { case waitingForFirstPoll, unchanged, changed, error(String) }

    public static let quietPeriod: TimeInterval = 3 * 60
    public static let maxWait: TimeInterval = 15 * 60
    public static let failureLimit = 3

    /// Polls that started before this time don't count: their result may predate a rearm.
    public var armedAt: Date
    public var baseline: [String]?
    public var baselineAt: Date?
    /// The latest lines when they differ from the baseline (nil when they're the same).
    public var current: [String]?
    /// When the latest lines were first seen, for the quiet period.
    public var currentSince: Date?
    /// When the lines first differed from the baseline in this change, for the maximum wait.
    public var differsSince: Date?
    public var wake: Wake?
    public var lastPollAt: Date?
    public var lastError: String?
    public var failures = 0
    /// The lead has been woken about the current run of failures.
    public var failureWoken = false

    public init(armedAt: Date) { self.armedAt = armedAt }

    var latest: [String]? { current ?? baseline }

    public var status: Status {
        if failures > 0, let lastError { return .error(lastError) }
        guard baseline != nil else { return .waitingForFirstPoll }
        return wake != nil || current != nil ? .changed : .unchanged
    }

    /// Forgets the baseline; the next poll takes a new one.
    public mutating func rearm(at now: Date) {
        self = LineWatch(armedAt: now)
    }

    /// Moves the baseline once the lead has its wake-up. `delivered` says whether the
    /// event with that ID has reached the lead (delivered, consumed, or no longer kept).
    @discardableResult
    public mutating func settle(delivered: (String) -> Bool) -> Bool {
        guard let wake, delivered(wake.eventID) else { return false }
        let latest = self.latest
        baseline = wake.lines; baselineAt = wake.observedAt; self.wake = nil
        current = latest == wake.lines ? nil : latest
        differsSince = current == nil ? nil : wake.observedAt
        return true
    }

    /// Records a successful poll. Returns the lines to wake the lead with, if this
    /// poll should do so; the caller then records the event with `woke`. `force`
    /// (the user's "Poll now") skips the quiet period.
    public mutating func observe(_ lines: [String], at now: Date, startedAt: Date? = nil, force: Bool = false) -> [String]? {
        if let startedAt, startedAt < armedAt { return nil }
        lastPollAt = now; lastError = nil; failures = 0; failureWoken = false
        guard let baseline else {
            self.baseline = lines; baselineAt = now; current = nil; currentSince = now; differsSince = nil
            return nil
        }
        if lines != latest { currentSince = now }
        current = lines == baseline ? nil : lines
        guard wake == nil else { return nil }
        guard current != nil else { differsSince = nil; return nil }
        let since = differsSince ?? now
        differsSince = since
        let quiet = now.timeIntervalSince(currentSince ?? now) >= Self.quietPeriod
        let waited = now.timeIntervalSince(since) >= Self.maxWait
        return force || quiet || waited ? lines : nil
    }

    /// Records a successful poll for a watch that wakes the lead as soon as it sees a change
    /// (`IssueWatch`, #287). Returns the lines to wake the lead with when they differ from
    /// the ones it last asked about: the waiting wake-up's, or the baseline. So a change
    /// seen while a wake-up waits for delivery asks for another rather than waiting for the
    /// first to be consumed; the caller replaces the waiting event if it hasn't been sent,
    /// and `woke` records the new one, whose delivery then moves the baseline. Lines equal
    /// to the baseline ask for nothing: the waiting wake-up still goes, and the next poll
    /// after it compares with its lines.
    public mutating func observeAtOnce(_ lines: [String], at now: Date, startedAt: Date? = nil) -> [String]? {
        if let startedAt, startedAt < armedAt { return nil }
        lastPollAt = now; lastError = nil; failures = 0; failureWoken = false
        guard let baseline else {
            self.baseline = lines; baselineAt = now; current = nil; currentSince = now; differsSince = nil
            return nil
        }
        if lines != latest { currentSince = now }
        current = lines == baseline ? nil : lines
        differsSince = current == nil ? nil : differsSince ?? now
        return lines == baseline || lines == wake?.lines ? nil : lines
    }

    /// Takes `lines` without a wake-up when all they do is drop lines, such as an issue
    /// the lead closed (#279). Returns true when it did. With no wake-up waiting they
    /// become the baseline. While one waits, only lines dropped from its lines count:
    /// they're recorded as the latest lines, `settle` moves the baseline to the wake-up's
    /// lines, and the next poll takes the removals.
    public mutating func absorbRemovals(_ lines: [String], at now: Date, startedAt: Date? = nil) -> Bool {
        if let startedAt, startedAt < armedAt { return false }
        guard let baseline else { return false }
        if let wake {
            guard lines != wake.lines, Set(lines).isSubset(of: Set(wake.lines)) else { return false }
            if lines != latest { currentSince = now }
            current = lines == baseline ? nil : lines
        } else {
            guard lines != baseline, Set(lines).isSubset(of: Set(baseline)) else { return false }
            self.baseline = lines; baselineAt = now; current = nil; currentSince = now; differsSince = nil
        }
        lastPollAt = now; lastError = nil; failures = 0; failureWoken = false
        return true
    }

    public mutating func woke(eventID: String, lines: [String], at now: Date) {
        wake = Wake(eventID: eventID, lines: lines, observedAt: now)
    }

    /// Records a failed poll. Returns true when this failure should wake the lead:
    /// the `failureLimit`th in a row, once until a poll succeeds.
    public mutating func fail(_ error: String, at now: Date, startedAt: Date? = nil) -> Bool {
        if let startedAt, startedAt < armedAt { return false }
        lastPollAt = now; lastError = String(error.prefix(1000)); failures += 1
        guard failures >= Self.failureLimit, !failureWoken else { return false }
        failureWoken = true
        return true
    }

    /// Lines removed (`- `) and added (`+ `), in the order they appear.
    public static func diff(from old: [String], to new: [String]) -> [String] {
        let difference = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [String] = [], i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) { result.append("- " + old[i]); i += 1 }
            else if j < new.count, inserted.contains(j) { result.append("+ " + new[j]); j += 1 }
            else { i += 1; j += 1 }
        }
        return result
    }
}
