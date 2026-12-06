import Foundation
import Darwin

#if DEBUG || YMUX_PROBE
/// For the perf probe: while one main-thread run-loop pass runs over 100 ms, a background
/// thread samples the main thread's stack and run state every 5 ms. A long pass in a perf
/// run then says what it was, without Time Profiler attached. Once per long pass, at about
/// 150 ms, it also takes every other thread's stack, for a main thread that is waiting on one.
///
/// The main thread is suspended only while its registers and frame chain are read into a
/// buffer allocated up front: it may hold the malloc lock, so nothing allocates meanwhile.
final class MainThreadSampler: @unchecked Sendable {
    struct LongPass {
        var start: Double, end: Double, cpu: Double
        var samples: [[UInt]] = []
        /// Mach run states, one per sample (1 running, 3 waiting, 4 uninterruptible).
        var states: [Int32] = []
        var others: [(name: String, state: Int32, stack: [UInt])] = []
    }
    static let threshold = 0.1, interval: useconds_t = 5000, othersAfter = 10
    private var lock = os_unfair_lock()
    private var passStart: Double?, passID = 0
    private var current = LongPass(start: 0, end: 0, cpu: 0), currentID = -1
    private var finished: [LongPass] = []
    private var running = true
    private let main: thread_act_t
    private let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: 512)

    /// Create on the main thread.
    init() {
        main = mach_thread_self()
        // YMUX_PERF_NO_SAMPLER: none, to compare with a build whose probe has no sampler.
        guard ProcessInfo.processInfo.environment["YMUX_PERF_NO_SAMPLER"] == nil else { return }
        #if arch(arm64)
        let thread = Thread { [unowned self] in self.loop() }
        thread.qualityOfService = .userInteractive
        thread.name = "perf-probe sampler"
        thread.start()
        #endif
    }
    func stop() { withLock { running = false } }

    private func withLock<T>(_ body: () -> T) -> T { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return body() }

    /// Called on the main thread when it wakes.
    func began(_ now: Double) { withLock { passStart = now } }
    /// Called on the main thread before it waits again, with the pass's CPU time.
    func ended(_ now: Double, cpu: Double) {
        withLock {
            if currentID == passID, !current.samples.isEmpty {
                current.end = now; current.cpu = cpu
                finished.append(current)
                if finished.count > 50 { finished.removeFirst() }
            }
            passStart = nil; passID += 1
        }
    }
    /// Long passes since the last call.
    func take() -> [LongPass] { withLock { defer { finished.removeAll() }; return finished } }

    private func loop() {
        while withLock({ running }) {
            usleep(Self.interval)
            let (start, id) = withLock { (passStart, passID) }
            guard let start, ProcessInfo.processInfo.systemUptime - start > Self.threshold else { continue }
            let state = runState(main)
            let n = sample(main)
            let stack = Array(UnsafeBufferPointer(start: buffer, count: n))
            let wantOthers = withLock { currentID == id ? current.samples.count == Self.othersAfter : false }
            let others = wantOthers ? otherThreads() : []
            withLock {
                guard passID == id else { return }
                if currentID != id { current = LongPass(start: start, end: 0, cpu: 0); currentID = id }
                current.samples.append(stack); current.states.append(state)
                if !others.isEmpty { current.others = others }
            }
        }
    }

    private func runState(_ thread: thread_act_t) -> Int32 {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? info.run_state : -1
    }

    /// The thread's return addresses, innermost first, into `buffer`. Pointer
    /// authentication bits are stripped (user addresses fit in 47 bits).
    private func sample(_ thread: thread_act_t) -> Int {
        #if arch(arm64)
        let mask: UInt = 0x7FFF_FFFF_FFFF
        guard thread_suspend(thread) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(thread) }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) { $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { thread_get_state(thread, ARM_THREAD_STATE64, $0, &count) } }
        guard kr == KERN_SUCCESS else { return 0 }
        var n = 0
        buffer[n] = UInt(state.__pc) & mask; n += 1
        buffer[n] = UInt(state.__lr) & mask; n += 1
        var fp = UInt(state.__fp)
        var frame: (UInt, UInt) = (0, 0)
        while fp != 0, fp & 7 == 0, n < 512 {
            var size: vm_size_t = 0
            let r = withUnsafeMutablePointer(to: &frame) { vm_read_overwrite(mach_task_self_, vm_address_t(fp), 16, vm_address_t(UInt(bitPattern: $0)), &size) }
            guard r == KERN_SUCCESS, frame.1 != 0 else { break }
            buffer[n] = frame.1 & mask; n += 1
            guard frame.0 > fp else { break }
            fp = frame.0
        }
        return n
        #else
        return 0
        #endif
    }

    private func otherThreads() -> [(name: String, state: Int32, stack: [UInt])] {
        var list: thread_act_array_t?, count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)) }
        let me = mach_thread_self()
        var result: [(name: String, state: Int32, stack: [UInt])] = []
        for i in 0..<Int(count) {
            let thread = list[i]
            guard thread != me, thread != main else { continue }
            var name = [CChar](repeating: 0, count: 64)
            if let p = pthread_from_mach_thread_np(thread) { pthread_getname_np(p, &name, 64) }
            let state = runState(thread), n = sample(thread)
            result.append((String(cString: name), state, Array(UnsafeBufferPointer(start: buffer, count: n))))
        }
        return result
    }
}

extension MainThreadSampler.LongPass {
    private static var names: [UInt: String] = [:]
    /// "Type.method + 0x1c (image)", demangled where the image has the symbol.
    static func symbol(_ address: UInt) -> String {
        if let name = names[address] { return name }
        var info = Dl_info(), name = String(format: "0x%lx", address)
        if dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 {
            let image = info.dli_fname.map { String(cString: $0).split(separator: "/").last.map(String.init) ?? "" } ?? "?"
            if let s = info.dli_sname {
                let raw = String(cString: s)
                name = "\(demangle(raw)) (\(image))"
            } else if let base = info.dli_fbase {
                name = String(format: "%@ + 0x%lx", image, address - UInt(bitPattern: base))
            }
        }
        names[address] = name
        return name
    }
    private static let swiftDemangle: (@convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?)? = {
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(f, to: (@convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?).self)
    }()
    static func demangle(_ raw: String) -> String {
        guard raw.hasPrefix("$s") || raw.hasPrefix("_$s"), let f = swiftDemangle else { return raw }
        return raw.withCString { c in
            guard let out = f(c, strlen(c), nil, nil, 0) else { return raw }
            defer { free(out) }
            let s = String(cString: out)
            return s.count > 160 ? String(s.prefix(160)) + "…" : s
        }
    }

    /// One block for the probe's log: duration, CPU, run states, the functions most samples
    /// were in, one whole stack, and other threads' stacks if the main thread mostly waited.
    func report() -> String {
        let states = Dictionary(grouping: self.states, by: { $0 }).mapValues(\.count)
        let running = states[1] ?? 0, waiting = (states[3] ?? 0) + (states[4] ?? 0)
        var lines = [String(format: "duration=%.0f ms cpu=%.0f ms samples=%d (every 5 ms after 100 ms) main running=%d waiting=%d other=%d",
                            (end - start) * 1000, cpu * 1000, samples.count, running, waiting, samples.count - running - waiting)]
        var inclusive: [String: Int] = [:]
        for stack in samples { for name in Set(stack.map(Self.symbol)) { inclusive[name, default: 0] += 1 } }
        let ignored = ["start (dyld)", "main (ymux)", "NSApplicationMain (AppKit)", "-[NSApplication run] (AppKit)", "CFRunLoopRunSpecific (CoreFoundation)", "__CFRunLoopRun (CoreFoundation)"]
        lines.append("  most samples in (inclusive):")
        for (name, n) in inclusive.filter({ !ignored.contains($0.key) }).sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }).prefix(30) {
            lines.append("    \(n)/\(samples.count) \(name)")
        }
        if let middle = samples.isEmpty ? nil : samples[samples.count / 2] {
            lines.append("  main stack, sample \(samples.count / 2 + 1) of \(samples.count):")
            for address in middle.prefix(60) { lines.append("    " + Self.symbol(address)) }
        }
        if waiting * 2 >= samples.count, !others.isEmpty {
            lines.append("  other threads at sample \(MainThreadSampler.othersAfter + 1) (main mostly waiting):")
            for t in others where t.stack.count > 2 {
                lines.append("    thread \"\(t.name)\" state=\(t.state):")
                for address in t.stack.prefix(14) { lines.append("      " + Self.symbol(address)) }
            }
        }
        return lines.joined(separator: "\n")
    }
}
#endif
