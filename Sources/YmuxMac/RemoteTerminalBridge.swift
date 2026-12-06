import Foundation
import Darwin

/// The private Unix socket a remote terminal's `nc` connects to. Thread-safe: input
/// arrives on its queue and output may be written from any thread, in order.
public final class RemoteTerminalBridge: @unchecked Sendable {
    public struct Failure: Error, LocalizedError { let text: String; init(_ text: String) { self.text = text }; public var errorDescription: String? { text } }
    public let directory: URL, name: String
    public var path: String { directory.appendingPathComponent(name + ".sock").path }
    /// Called on the bridge's queue with what the user typed.
    public var onInput: (@Sendable (Data) -> Void)? {
        get { queue.sync { input } }
        set { queue.async { [self] in input = newValue; if let newValue, !early.isEmpty { newValue(early); early = Data() } } }
    }
    private let queue = DispatchQueue(label: "ymux.remote-terminal", qos: .userInteractive)
    private var listener: Int32 = -1, client: Int32 = -1
    private var acceptSource: DispatchSourceRead?, readSource: DispatchSourceRead?, writeSource: DispatchSourceWrite?
    private var pending = Data(), early = Data()
    private var input: (@Sendable (Data) -> Void)?
    private var closed = false

    public init() throws {
        // A short path: a socket's path is limited to 104 bytes.
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-rt", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        name = String(UUID().uuidString.prefix(12))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("Can't open a terminal socket") }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(directory.appendingPathComponent(name + ".sock").path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { Darwin.close(fd); throw Failure("The terminal socket's path is too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in raw.copyBytes(from: bytes + [0]) }
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, listen(fd, 1) == 0 else { Darwin.close(fd); throw Failure("Can't open a terminal socket: \(String(cString: strerror(errno)))") }
        chmod(directory.appendingPathComponent(name + ".sock").path, 0o600)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept() }
        acceptSource = source; source.resume()
    }
    private func accept() {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0, client < 0 else { if fd >= 0 { Darwin.close(fd) }; return }
        client = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // One viewer: stop listening and remove the name.
        acceptSource?.cancel(); acceptSource = nil; Darwin.close(listener); listener = -1
        unlink(path)
        let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        read.setEventHandler { [weak self] in self?.readInput() }
        readSource = read; read.resume()
        flushPending()
    }
    private func readInput() {
        var buffer = [UInt8](repeating: 0, count: 16384)
        while client >= 0 {
            let n = Darwin.read(client, &buffer, buffer.count)
            if n > 0 {
                let data = Data(buffer[0..<n])
                if let input { input(data) } else { early.append(data) }
                continue
            }
            if n == 0 || (errno != EAGAIN && errno != EINTR) { shutdownClient() }
            return
        }
    }
    /// Queues output for the terminal; it's written once `nc` has connected.
    public func write(_ data: Data) {
        queue.async { [self] in
            guard !closed else { return }
            pending.append(data)
            if pending.count > 32 * 1024 * 1024 { pending.removeFirst(pending.count - 32 * 1024 * 1024) }
            flushPending()
        }
    }
    private func flushPending() {
        guard client >= 0, !pending.isEmpty else { return }
        let written = pending.withUnsafeBytes { raw in Darwin.write(client, raw.baseAddress!, raw.count) }
        if written > 0 { pending.removeFirst(written) }
        else if written < 0, errno != EAGAIN, errno != EINTR { shutdownClient(); return }
        if !pending.isEmpty, writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: client, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.flushPending()
                if self.pending.isEmpty { self.writeSource?.cancel(); self.writeSource = nil }
            }
            writeSource = source; source.resume()
        }
    }
    private func shutdownClient() {
        readSource?.cancel(); readSource = nil; writeSource?.cancel(); writeSource = nil
        if client >= 0 { Darwin.close(client); client = -1 }
    }
    public func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            shutdownClient()
            acceptSource?.cancel(); acceptSource = nil
            if listener >= 0 { Darwin.close(listener); listener = -1 }
            unlink(path)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name + ".command"))
        }
    }
}
