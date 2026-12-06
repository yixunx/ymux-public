import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A host API connection over a byte stream: a Unix socket to `ymuxd`, or the stdin
/// and stdout of `coder ssh <workspace> -- ymuxd connect` (docs/ymuxd.md). Lines are
/// UTF-8 JSON ending in "\n", as on every transport (docs/host-api.md).
///
/// A thread of its own reads; `send` queues the write on a serial queue, so it never
/// blocks its caller. `close` (or the other end closing) ends `receive` with nil.
public final class StreamHostConnection: HostConnection, @unchecked Sendable {
    private let input: Int32, output: Int32, ownsDescriptors: Bool
    private let writes = DispatchQueue(label: "ymux.stream-connection.write")
    private let lock = NSLock()
    private var lines: [String] = []
    private var waiter: CheckedContinuation<String?, Never>?
    private var ended = false
    private var closed = false
    /// The longest line accepted (the host API's own limit is lower).
    public static let maximumLine = 64 * 1024 * 1024

    /// `input` and `output` may be the same descriptor (a socket). With `ownsDescriptors`,
    /// `close` closes them.
    public init(input: Int32, output: Int32, ownsDescriptors: Bool = true) {
        self.input = input; self.output = output; self.ownsDescriptors = ownsDescriptors
        // A write after the other end left must fail, not end the process with SIGPIPE.
        #if canImport(Darwin)
        var on: Int32 = 1
        _ = setsockopt(output, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))  // a socket
        _ = fcntl(output, F_SETNOSIGPIPE, 1)  // a pipe
        #else
        _ = Self.ignoreBrokenPipes  // Linux has neither; ignore SIGPIPE once, process-wide
        #endif
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "ymux.stream-connection.read"
        thread.start()
    }

    private func readLoop() {
        var pending = [UInt8](), buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(input, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            pending.append(contentsOf: buffer[0..<n])
            var start = 0
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                deliver(String(decoding: pending[start..<newline], as: UTF8.self))
                start = newline + 1
            }
            pending.removeFirst(start)
            if pending.count > Self.maximumLine { break }
        }
        finish()
    }
    private func deliver(_ line: String) {
        lock.lock()
        if let waiter { self.waiter = nil; lock.unlock(); waiter.resume(returning: line); return }
        lines.append(line); lock.unlock()
    }
    private func finish() {
        lock.lock(); ended = true
        let waiter = self.waiter; self.waiter = nil; lock.unlock()
        waiter?.resume(returning: nil)
    }

    public func send(_ line: String) {
        let data = Array((line + "\n").utf8)
        writes.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            var offset = 0
            while offset < data.count {
                let n = data.withUnsafeBytes { raw -> Int in
                    #if canImport(Darwin)
                    return Darwin.write(output, raw.baseAddress! + offset, raw.count - offset)
                    #elseif canImport(Glibc)
                    return Glibc.write(output, raw.baseAddress! + offset, raw.count - offset)
                    #else
                    return Musl.write(output, raw.baseAddress! + offset, raw.count - offset)
                    #endif
                }
                if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return }
            }
        }
    }

    public func receive() async -> String? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !lines.isEmpty { let line = lines.removeFirst(); lock.unlock(); continuation.resume(returning: line); return }
            if ended { lock.unlock(); continuation.resume(returning: nil); return }
            waiter = continuation; lock.unlock()
        }
    }

    public func close() {
        let first = lock.withLock { () -> Bool in defer { closed = true }; return !closed }
        guard first else { return }
        // Shutting the socket down wakes the reading thread; pipes just close.
        _ = shutdown(input, Int32(SHUT_RDWR))
        if ownsDescriptors {
            writes.async { [input, output] in
                _ = Self.closeFD(input)
                if output != input { _ = Self.closeFD(output) }
            }
        }
    }
    #if !canImport(Darwin)
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN); return () }()
    #endif
    private static func closeFD(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #elseif canImport(Glibc)
        return Glibc.close(fd)
        #else
        return Musl.close(fd)
        #endif
    }
}
