import Foundation
import Darwin

/// Records short main-thread stalls (#485), which `MainThreadWatchdog` (30 s and more) doesn't:
/// a pause in typing of a few hundred milliseconds. A run-loop observer times every stretch the
/// main thread spends in one callout; each one of `threshold` or more gets a line in `log` with
/// when, how long, and `context` (whether ymux was in front, whether the user was typing). A
/// utility-queue timer looks every `interval`, and once a stall has gone on for `threshold` it
/// reads the main thread's stack every `sampleEvery` until it ends; at most one stall per
/// `minimumGap` is recorded with stacks, and at most one line a second without.
///
/// Like `MainThreadWatchdog`, the stacks are code addresses with image and symbol names: no
/// prompts, terminal text, environment or file paths. The log is kept under `limit` bytes, with
/// one older file (`<name>.1`). It only records.
public final class MainThreadStallRecorder: @unchecked Sendable {
    public let log: URL
    /// What to note about a stall when it ends, on the main thread: cheap, and nothing the user wrote.
    /// Gets the stall's duration in seconds.
    public var context: (@MainActor (TimeInterval) -> String)?
    private let threshold: UInt64, interval: TimeInterval, sampleEvery: TimeInterval, minimumGap: UInt64, limit: Int
    private let queue = DispatchQueue(label: "ymux.main-thread-stalls", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var observer: CFRunLoopObserver?
    private let mainThread: thread_act_t
    static let maxSamples = 150

    // Shared with the main thread's observer, under `lock`.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    /// Uptime when the main thread's current callout began; 0 while it sleeps.
    private var busySince: UInt64 = 0
    /// The callout the queue is reading stacks of, so its end is recorded with them.
    private var watching: UInt64 = 0
    // The queue's own.
    private var sampling: (since: UInt64, stacks: [[UInt]])?
    private var lastRecord: UInt64 = 0, lastLine: UInt64 = 0
    private var unlogged = (count: 0, longest: UInt64(0))

    /// Starts watching. Call on the main thread.
    public init(log: URL, threshold: TimeInterval = 0.1, interval: TimeInterval = 0.05, sampleEvery: TimeInterval = 0.015, minimumGap: TimeInterval = 30, limit: Int = 1_000_000) {
        precondition(Thread.isMainThread)
        self.log = log; self.threshold = UInt64(threshold * 1e9); self.interval = interval; self.sampleEvery = sampleEvery
        self.minimumGap = UInt64(minimumGap * 1e9); self.limit = limit
        mainThread = mach_thread_self()
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        busySince = Self.uptime()
        let activities: CFRunLoopActivity = [.entry, .beforeTimers, .beforeSources, .beforeWaiting, .afterWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, 0) { [weak self] _, activity in
            self?.mainPass(sleeping: activity == .beforeWaiting)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes); self.observer = observer
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.check() }
        self.timer = timer
        schedule(every: interval)
        timer.resume()
    }
    deinit {
        timer?.cancel()
        if let observer { CFRunLoopObserverInvalidate(observer) }
        mach_port_deallocate(mach_task_self_, mainThread)
        lock.deinitialize(count: 1); lock.deallocate()
    }
    /// Waits for what's queued for the log, for tests.
    func flush() { queue.sync {} }

    private static func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    private func schedule(every seconds: TimeInterval) {
        timer?.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(max(1, Int(seconds * 400))))
    }

    // On the main thread, between callouts of its run loop.
    private func mainPass(sleeping: Bool) {
        let now = Self.uptime()
        os_unfair_lock_lock(lock)
        let since = busySince, sampled = watching != 0 && watching == since
        busySince = sleeping ? 0 : now
        if sampled { watching = 0 }
        os_unfair_lock_unlock(lock)
        guard since != 0, now > since, now - since >= threshold else { return }
        let note = MainActor.assumeIsolated { context?(Double(now - since) / 1e9) } ?? ""
        let ended = Date()
        queue.async { self.stalled(since: since, duration: now - since, ended: ended, note: note, sampled: sampled) }
    }

    // On the queue.
    private func check() {
        let now = Self.uptime()
        os_unfair_lock_lock(lock)
        let since = busySince
        os_unfair_lock_unlock(lock)
        if let current = sampling {
            guard since == current.since else { schedule(every: interval); return }
            if current.stacks.count < Self.maxSamples { sampling?.stacks.append(ThreadStacks.stack(of: mainThread)) }
            return
        }
        guard since != 0, now > since, now - since >= threshold, lastRecord == 0 || now - lastRecord >= minimumGap else { return }
        os_unfair_lock_lock(lock)
        let still = busySince == since
        if still { watching = since }
        os_unfair_lock_unlock(lock)
        guard still else { return }
        sampling = (since, [ThreadStacks.stack(of: mainThread)])
        schedule(every: sampleEvery)
    }

    /// Records a stall that has ended as if `now` were the queue's time, for tests.
    func record(duration: TimeInterval, now: TimeInterval) {
        queue.sync { stalled(since: 0, duration: UInt64(duration * 1e9), ended: Date(), note: "", sampled: false, now: UInt64(now * 1e9)) }
    }

    private func stalled(since: UInt64, duration: UInt64, ended: Date, note: String, sampled: Bool, now: UInt64 = MainThreadStallRecorder.uptime()) {
        let started = ended.addingTimeInterval(-Double(duration) / 1e9)
        var line = String(format: "%@ main thread stalled %.0f ms", Self.stamp(started), Double(duration) / 1e6) + (note.isEmpty ? "" : " (\(note))")
        let stacks = sampled && sampling?.since == since ? sampling?.stacks : nil
        if sampled, sampling?.since == since { sampling = nil }
        guard stacks != nil || lastLine == 0 || now - lastLine >= 1_000_000_000 else {
            unlogged.count += 1; unlogged.longest = max(unlogged.longest, duration); return
        }
        if unlogged.count > 0 {
            line += String(format: "; %d more since the last line, the longest %.0f ms", unlogged.count, Double(unlogged.longest) / 1e6)
            unlogged = (0, 0)
        }
        lastLine = now
        guard let stacks, !stacks.isEmpty else { RotatingLog.append(line + "\n", to: log, limit: limit); return }
        lastRecord = now
        RotatingLog.append(line + "\n" + ThreadStacks.summary(stacks, every: sampleEvery) + "\n", to: log, limit: limit)
    }

    private static func stamp(_ date: Date) -> String {
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; format.timeZone = .current
        return format.string(from: date)
    }
}
