import Foundation
import YmuxProtocol

/// The maintenance tick's progress (#444): when the current tick started, the step it is
/// waiting on and how long before the next note that it is still waiting.
struct MaintenanceProgress {
    var tickStartedAt: Date?
    var step = ""
    var stepStartedAt: Date?
    /// How long the tick has to run before the next "still waiting" note.
    var reportAfter: TimeInterval = MaintenanceProgress.firstReport
    var reported = false
    static let firstReport: TimeInterval = 60
}

/// Watches and triggers poll on their own loop (#444).
///
/// Until 0.299.0 they polled from the maintenance tick, which runs its steps one after another
/// and awaits several of them: `connect()` (which returns only once every saved session has been
/// restored), goal-owner reconciliation, review and idle-mail delivery, and session reconciliation.
/// While one of those waited, no tick ran, so no watch polled: after a relaunch the first tick
/// polled, then awaited `connect()`, and the watches stayed silent for hours. Their tick only
/// starts detached polls, so it never waits on anything and can run every two seconds by itself.
@MainActor extension Coordinator {
    nonisolated static let watchTickNanoseconds: UInt64 = 2_000_000_000
    /// A watch that hasn't polled for this many intervals is shown as stale (#444).
    nonisolated static let staleWatchFactor: Double = 3

    func startWatchLoop() {
        guard watchTask == nil else { return }
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.watchTick()
                do { try await Task.sleep(nanoseconds: Coordinator.watchTickNanoseconds) } catch { break }
            }
        }
    }
    func stopWatchLoop() { watchTask?.cancel(); watchTask = nil }

    /// Starts the polls that are due: pull request watches, issue watches and script triggers.
    /// Not in a maintenance wake, whose network may not reach GitHub: those polls would count as
    /// failures (#412). Also notes a maintenance tick that has waited too long.
    func watchTick() {
        guard maintenanceEnabled else { return }
        noteMaintenanceStall(now: Date())
        guard systemFullyAwake?() != false else { return }
        let now = watchClock()
        pullRequestWatchTick(now: now)
        issueWatchTick(now: now)
        // Script triggers share their bookkeeping and the limit of 4 polls at once.
        scriptTriggerTick(now: now)
    }

    /// Whether a group of watches that share one poll is due: its shortest interval has passed
    /// since its last poll started, the user asked for a poll, or a watch in it was just armed
    /// (or rearmed) and has no baseline yet. That poll runs at once, so the baseline is what the
    /// watch saw when the lead armed it, not what it sees an interval later (#444).
    func watchPollIsDue(_ key: String, watches: [LineWatch], interval: TimeInterval, now: Date) -> Bool {
        if pullRequestPollsForced[key]?.isEmpty == false { return true }
        if watches.contains(where: { $0.baseline == nil && $0.lastPollAt == nil }) { return true }
        let last = pullRequestPolls[key] ?? watches.compactMap(\.lastPollAt).max() ?? .distantPast
        return now.timeIntervalSince(last) >= interval
    }

    // MARK: Maintenance tick progress

    func beginMaintenanceTick(_ now: Date = Date()) {
        maintenanceProgress = MaintenanceProgress(tickStartedAt: now)
    }
    /// Names the step the tick is about to wait on.
    func maintenanceStep(_ step: String) {
        maintenanceProgress.step = step; maintenanceProgress.stepStartedAt = Date()
    }
    func finishMaintenanceTick(_ now: Date = Date()) {
        let progress = maintenanceProgress
        maintenanceProgress = MaintenanceProgress()
        guard progress.reported, let started = progress.tickStartedAt else { return }
        logMaintenance("maintenance tick finished after \(Int(now.timeIntervalSince(started)))s; it waited at \(progress.step.isEmpty ? "its start" : progress.step)")
    }
    /// Writes a line to `maintenance.log` when a maintenance tick has waited a minute, then again
    /// each time the wait doubles, up to once an hour; the first note of a tick is also an
    /// event (`maintenance.stalled`), so the events table shows when it happened.
    func noteMaintenanceStall(now: Date) {
        guard let started = maintenanceProgress.tickStartedAt else { return }
        let waited = now.timeIntervalSince(started)
        guard waited >= maintenanceProgress.reportAfter else { return }
        let p = maintenanceProgress
        var line = "maintenance tick waiting \(Int(waited))s at \(p.step.isEmpty ? "its start" : p.step)"
        if let stepStart = p.stepStartedAt { line += " (this step for \(Int(now.timeIntervalSince(stepStart)))s)" }
        if !restoringSessionIDs.isEmpty {
            line += "; restoring \(restoringSessionIDs.count) session(s): " + restoringSessionIDs.sorted().prefix(6).map { String($0.prefix(8)) }.joined(separator: ", ")
        }
        line += "; connection: \(connection)" + (busy ? ", busy" : "") + (hostDraining ? ", draining" : "")
        logMaintenance(line)
        maintenanceProgress.reportAfter = min(p.reportAfter * 2, p.reportAfter + 3600)
        if !p.reported { maintenanceProgress.reported = true; persistInBackground("maintenance.stalled") }
    }
    func logMaintenance(_ text: String) {
        HibernationLog.append("\(HostISO8601().string(from: Date())) \(text)", to: directory.appendingPathComponent("maintenance.log"))
    }

    // MARK: Stale watches

    /// The note `ymux_read_goal` adds to a check whose watch hasn't polled for more than
    /// 3 × its interval (#444), so the lead reads the source itself.
    nonisolated static func staleWatchNote(_ check: GoalCheck, since: Date, now: Date) -> String {
        let what = check.prWatch != nil ? "the pull request" : check.issueWatch != nil ? "the repository's issues" : "what the trigger watches"
        let minutes = Int(now.timeIntervalSince(since) / 60)
        return "ymux hasn't polled this watch since \(HostISO8601().string(from: since)) (\(minutes) min, more than \(Int(staleWatchFactor)) × every_seconds), "
            + "so a change since then may not have woken you. Read \(what) yourself and don't rely on this watch until last_poll_at moves again."
    }
}

extension GoalCheck {
    /// When this check's watch last polled (or was armed, if it hasn't polled since), if that is
    /// more than `Coordinator.staleWatchFactor` times its interval ago (#444); nil otherwise, and
    /// for a check without a watch. A failing script trigger's interval grows, so it is measured
    /// against the grown one. Callers check that the watch should poll: only an active goal's
    /// watches do, and a script trigger's only while a version approved for it runs.
    public func watchStaleSince(now: Date) -> Date? {
        guard let wait = trigger else { return nil }
        let interval = wait.isBuiltin ? TimeInterval(wait.everySeconds) : Coordinator.triggerInterval(wait.everySeconds, failures: wait.watch.failures)
        let since = wait.watch.lastPollAt ?? wait.watch.armedAt
        return now.timeIntervalSince(since) > Coordinator.staleWatchFactor * interval ? since : nil
    }
}
