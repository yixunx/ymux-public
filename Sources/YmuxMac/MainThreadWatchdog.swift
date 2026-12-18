import Foundation
import Darwin

/// Records when the main thread stops answering (#481): after `threshold` seconds it appends
/// the time the block started, how long it has lasted and every thread's stack to `log`,
/// and later when the main thread ran again. It only records; it never ends the app.
///
/// An observer on the main run loop marks each pass and each sleep, so an idle app wakes
/// nothing; a utility-queue timer looks every `interval` seconds. Durations use the uptime
/// clock, which stops while the Mac sleeps, so sleep never counts as a block. The stacks
/// are code addresses with their image and symbol names: no prompts, terminal text,
/// environment or file paths. The log is kept under `limit` bytes, with one older file
/// (`<name>.1`).
public final class MainThreadWatchdog: @unchecked Sendable {
    public let log: URL
    private let threshold: UInt64, limit: Int
    private let queue = DispatchQueue(label: "ymux.main-thread-watchdog", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var observer: CFRunLoopObserver?
    private let mainThread: thread_act_t

    // Shared with the main thread's observer, under `lock`.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    /// Uptime of the main thread's last pass while it runs; 0 while it sleeps.
    private var busySince: UInt64
    /// Set while a block is in the log, so the main thread's next pass records the end.
    private var reported: UInt64 = 0
    // The watchdog queue's own.
    private var lastNote: UInt64 = 0

    /// Starts watching. Call on the main thread.
    public init(log: URL, threshold: TimeInterval = 30, interval: TimeInterval = 5, limit: Int = 1_000_000) {
        precondition(Thread.isMainThread)
        self.log = log; self.threshold = UInt64(threshold * 1e9); self.limit = limit
        mainThread = mach_thread_self()
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        busySince = Self.uptime()
        let activities: CFRunLoopActivity = [.entry, .beforeTimers, .beforeSources, .beforeWaiting, .afterWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, 0) { [weak self] _, activity in
            self?.mainPass(sleeping: activity == .beforeWaiting)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes); self.observer = observer
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 200)))
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume(); self.timer = timer
    }
    deinit {
        timer?.cancel()
        if let observer { CFRunLoopObserverInvalidate(observer) }
        mach_port_deallocate(mach_task_self_, mainThread)
        lock.deinitialize(count: 1); lock.deallocate()
    }

    /// Adds a line to the log, for other things worth knowing after a hang.
    public func note(_ text: String) { queue.async { self.append(Self.stamp(Date()) + " " + text + "\n") } }
    /// Waits for what's queued for the log, for tests.
    func flush() { queue.sync {} }

    private static func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    private static func stamp(_ date: Date) -> String {
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; format.timeZone = .current
        return format.string(from: date)
    }
    private static func seconds(_ ns: UInt64) -> String { String(format: "%.1f", Double(ns) / 1e9) }

    // On the main thread, at every pass of its run loop.
    private func mainPass(sleeping: Bool) {
        let now = Self.uptime()
        os_unfair_lock_lock(lock)
        let ended = reported; reported = 0
        busySince = sleeping ? 0 : now
        os_unfair_lock_unlock(lock)
        if ended != 0 {
            let duration = now - ended
            queue.async { self.append("\(Self.stamp(Date())) main thread ran again after \(Self.seconds(duration)) s\n\n") }
        }
    }

    // On the watchdog queue.
    private func check() {
        let now = Self.uptime()
        os_unfair_lock_lock(lock)
        let since = busySince, already = reported
        os_unfair_lock_unlock(lock)
        guard since != 0, now > since, now - since >= threshold else { return }
        let blocked = now - since
        if already == 0 {
            os_unfair_lock_lock(lock)
            // Unless the main thread ran again just now, its next pass records the end, after this.
            let still = busySince == since
            if still { reported = since }
            os_unfair_lock_unlock(lock)
            guard still else { return }
            let stacks = ThreadStacks.capture(main: mainThread)
            let start = Date().addingTimeInterval(-Double(blocked) / 1e9)
            append("\(Self.stamp(Date())) main thread blocked since \(Self.stamp(start)) (\(Self.seconds(blocked)) s, not counting sleep)\n" + stacks)
            lastNote = now
        } else if now - lastNote >= 300_000_000_000 {
            append("\(Self.stamp(Date())) main thread still blocked after \(Self.seconds(blocked)) s\n")
            lastNote = now
        }
    }

    private func append(_ text: String) { RotatingLog.append(text, to: log, limit: limit) }
}

/// A log file kept under `limit` bytes, with one older file (`<name>.1`); only its owner can read it.
enum RotatingLog {
    static func append(_ text: String, to log: URL, limit: Int) {
        let files = FileManager.default
        try? files.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? files.attributesOfItem(atPath: log.path))?[.size] as? Int, size + text.utf8.count > limit {
            let older = log.appendingPathExtension("1")
            try? files.removeItem(at: older); try? files.moveItem(at: log, to: older)
        }
        if !files.fileExists(atPath: log.path) { files.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8).prefix(limit))
    }
}

/// Every thread's stack, read in this process without a debugger: each thread is suspended
/// just long enough to copy its frame pointers. Nothing allocates while one is suspended,
/// since it may hold the allocator's lock.
enum ThreadStacks {
    private static let maxFrames = 64

    static func capture(main: thread_act_t) -> String {
        var list: thread_act_array_t?, count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return "  (threads unavailable)\n" }
        defer {
            for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        let me = mach_thread_self(); defer { mach_port_deallocate(mach_task_self_, me) }
        let frames = UnsafeMutablePointer<UInt>.allocate(capacity: maxFrames); defer { frames.deallocate() }
        // Read every stack first, then name them; main first, then the others grouped by identical stack.
        var mainStack: [UInt]?, mainName = "", groups: [[UInt]: [String]] = [:], order: [[UInt]] = []
        for i in 0..<Int(count) where list[i] != me {
            let thread = list[i]
            let n = walk(thread, into: frames)
            let stack = Array(UnsafeBufferPointer(start: frames, count: n)), name = threadName(thread)
            if thread == main { mainStack = stack; mainName = name; continue }
            let shown = Array(stack.prefix(24))
            if groups[shown] == nil { order.append(shown) }
            groups[shown, default: []].append(name.isEmpty ? "unnamed" : name)
        }
        let symbols = Symbols(order.flatMap { $0 } + (mainStack ?? []))
        var text = mainStack.map { "  Thread main" + (mainName.isEmpty ? "" : " \"\(mainName)\"") + ":\n" + symbols.describe($0) } ?? "  (main thread not found)\n"
        for stack in order {
            let names = groups[stack] ?? []
            let counts = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.key < $1.key }.map { $0.value > 1 ? "\($0.key) ×\($0.value)" : $0.key }
            text += "  \(names.count) thread\(names.count == 1 ? "" : "s") (\(counts.joined(separator: ", "))):\n" + symbols.describe(stack)
        }
        return text
    }

    /// One thread's stack (#485): its program counter and return addresses, outermost last.
    static func stack(of thread: thread_act_t) -> [UInt] {
        let frames = UnsafeMutablePointer<UInt>.allocate(capacity: maxFrames); defer { frames.deallocate() }
        let n = walk(thread, into: frames)
        return Array(UnsafeBufferPointer(start: frames, count: n))
    }
    /// Samples of one thread's stack: the functions most samples were in, and the first sample in full.
    static func summary(_ stacks: [[UInt]], every interval: TimeInterval) -> String {
        let symbols = Symbols(stacks.flatMap { $0 })
        // How many samples each function is in, and how close to the innermost frame it comes:
        // of functions in as many samples, the innermost say most about where the time went.
        var inclusive: [String: Int] = [:], depth: [String: Int] = [:]
        for stack in stacks {
            for (i, name) in stack.map(symbols.function).enumerated() { depth[name] = min(depth[name] ?? .max, i) }
            for name in Set(stack.map(symbols.function)) { inclusive[name, default: 0] += 1 }
        }
        let runLoop = ["start", "main", "NSApplicationMain", "-[NSApplication run]", "CFRunLoopRunSpecific", "__CFRunLoopRun", "_NSApplicationMain", "-[NSApplication(NSEventRouting) _nextEventMatchingEventMask:untilDate:inMode:dequeue:]"]
        var text = String(format: "  %d samples of the main thread, every %.0f ms; most samples in:\n", stacks.count, interval * 1000)
        for (name, n) in inclusive.filter({ !runLoop.contains($0.key) }).sorted(by: { $0.value != $1.value ? $0.value > $1.value : (depth[$0.key] ?? 0, $0.key) < (depth[$1.key] ?? 0, $1.key) }).prefix(20) {
            text += "    \(n)/\(stacks.count) \(name)\n"
        }
        return text + "  first sample:\n" + symbols.describe(stacks[0])
    }

    private static func threadName(_ thread: thread_act_t) -> String {
        guard let pthread = pthread_from_mach_thread_np(thread) else { return "" }
        var buffer = [CChar](repeating: 0, count: 64)
        guard pthread_getname_np(pthread, &buffer, buffer.count) == 0 else { return "" }
        return String(cString: buffer)
    }

    /// The thread's program counter, link register and frame-pointer chain.
    private static func walk(_ thread: thread_act_t, into frames: UnsafeMutablePointer<UInt>) -> Int {
        var low: UInt = 0, high: UInt = 0
        if let pthread = pthread_from_mach_thread_np(thread) {
            high = UInt(bitPattern: pthread_get_stackaddr_np(pthread)); low = high &- UInt(pthread_get_stacksize_np(pthread))
        }
        guard thread_suspend(thread) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(thread) }
        var n = 0
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let got = withUnsafeMutablePointer(to: &state) { $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(thread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &size) } }
        guard got == KERN_SUCCESS else { return 0 }
        // A thread that hasn't started running yet has neither. (No array literal: it could allocate.)
        let pc = strip(UInt(state.__pc)), lr = strip(UInt(state.__lr))
        if pc != 0 { frames[n] = pc; n += 1 }
        if lr != 0 { frames[n] = lr; n += 1 }
        var fp = UInt(state.__fp)
        #elseif arch(x86_64)
        var state = x86_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let got = withUnsafeMutablePointer(to: &state) { $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(thread, thread_state_flavor_t(x86_THREAD_STATE64), $0, &size) } }
        guard got == KERN_SUCCESS else { return 0 }
        if state.__rip != 0 { frames[0] = UInt(state.__rip); n = 1 }
        var fp = UInt(state.__rbp)
        #endif
        // Each frame record is the caller's frame pointer and then the return address.
        while n < maxFrames, low != 0, fp >= low, fp &+ 16 <= high, fp % 8 == 0 {
            let record = UnsafePointer<UInt>(bitPattern: fp)!
            let next = record[0], address = strip(record[1])
            if address == 0 { break }
            frames[n] = address; n += 1
            if next <= fp { break }
            fp = next
        }
        return n
    }
    /// Drops a pointer-authentication signature.
    private static func strip(_ address: UInt) -> UInt { address & 0x0000_7FFF_FFFF_FFFF }

}

/// Image, offset and symbol for code addresses. The system's libraries export their symbols;
/// the app's own images are read with `atos`, once per image.
struct Symbols {
    private struct Place { let image: String; let base: UInt; let symbol: String? }
    private var places: [UInt: Place] = [:]

    init(_ addresses: [UInt]) {
        var own: [String: (base: UInt, addresses: Set<UInt>)] = [:]
        for address in Set(addresses) {
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let file = info.dli_fname else { continue }
            let path = String(cString: file), base = UInt(bitPattern: info.dli_fbase)
            let system = path.hasPrefix("/System/") || path.hasPrefix("/usr/lib/")
            let symbol = system ? info.dli_sname.map { String(cString: $0) + " + \(address &- UInt(bitPattern: info.dli_saddr))" } : nil
            if !system { own[path, default: (base, [])].addresses.insert(address) }
            // Only the file name: a path can hold the user's name.
            places[address] = Place(image: (path as NSString).lastPathComponent, base: base, symbol: symbol)
        }
        for (path, image) in own {
            for (address, name) in Self.atos(path: path, base: image.base, addresses: Array(image.addresses)) {
                if let place = places[address] { places[address] = Place(image: place.image, base: place.base, symbol: name) }
            }
        }
    }

    /// The function a frame is in, without the offset; the image's name when it's not known.
    func function(_ address: UInt) -> String {
        guard let place = places[address] else { return "?" }
        guard var symbol = place.symbol else { return place.image }
        if let paren = symbol.range(of: " (", options: .backwards), symbol.hasSuffix(")") { symbol = String(symbol[..<paren.lowerBound]) }
        if let plus = symbol.range(of: " + ", options: .backwards), symbol[plus.upperBound...].allSatisfy(\.isNumber) { symbol = String(symbol[..<plus.lowerBound]) }
        return symbol
    }

    /// One line per frame: image, offset in it and, where known, the symbol.
    func describe(_ stack: [UInt]) -> String {
        guard !stack.isEmpty else { return "    (stack unavailable)\n" }
        return stack.enumerated().map { i, address in
            let place = places[address]
            let offset = place.map { "\($0.image) + \(address &- $0.base)" } ?? String(format: "0x%lx", address)
            return String(format: "    %2d ", i) + offset + (place?.symbol.map { "  " + $0 } ?? "") + "\n"
        }.joined()
    }

    /// Names from the image's own symbol table; empty when it has none or `atos` is missing.
    private static func atos(path: String, base: UInt, addresses: [UInt]) -> [UInt: String] {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/atos") else { return [:] }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/atos")
        process.arguments = ["-o", path, "-l", String(format: "0x%lx", base)] + addresses.map { String(format: "0x%lx", $0) }
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [:] }
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        let found = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var names: [UInt: String] = [:]
        for (address, line) in zip(addresses, found) where !line.isEmpty && !line.hasPrefix("0x") {
            // "symbol (in image) + offset", maybe with "(File.swift:12)": keep the symbol and the offset or line.
            names[address] = line.replacingOccurrences(of: #" \(in [^)]*\)"#, with: "", options: .regularExpression)
        }
        return names
    }
}
