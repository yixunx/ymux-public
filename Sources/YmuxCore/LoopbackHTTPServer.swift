import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// ClaudeTransport's loopback listener on POSIX sockets, for Linux (`ymuxd`), where
/// Network.framework isn't available. It behaves as the Mac's: 127.0.0.1 on a free
/// port, at most 128 connections, each closed after 30 seconds, one request per
/// connection (`ClaudeTransport.parse`), answered and closed. It builds on macOS too,
/// so the tests cover it there; the Mac app keeps its Network.framework listener.
@MainActor final class LoopbackHTTPServer {
    let port: UInt16
    private let listener: Int32
    private var acceptSource: DispatchSourceRead?
    private final class Connection {
        let fd: Int32
        var source: DispatchSourceRead?
        var buffer = Data()
        init(fd: Int32) { self.fd = fd }
    }
    private var connections: [UUID: Connection] = [:]
    var maxConnections = 128
    var connectionLifetime: TimeInterval = 30
    /// Decides what the bytes received so far are.
    var parse: (Data) -> ClaudeTransport.Parsed = { _ in .invalid }
    /// Answers one request; the answer goes back as JSON (200), 202 Accepted, or closes the connection.
    var handle: (String, String, Object) async -> TransportReply = { _, _, _ in .json(UncheckedObject([:])) }

    init() throws {
        (listener, port) = try LoopbackListener.open(for: "Claude")
    }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptAll() } }
        source.setCancelHandler { [listener] in _ = Self.closeFD(listener) }
        acceptSource = source
        source.resume()
    }
    func stop() {
        acceptSource?.cancel(); acceptSource = nil
        for id in Array(connections.keys) { remove(id) }
    }

    private func acceptAll() {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            guard connections.count < maxConnections else { _ = Self.closeFD(fd); continue }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            #if canImport(Darwin)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let id = UUID(), connection = Connection(fd: fd)
            connections[id] = connection
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.receive(id) } }
            connection.source = source
            source.resume()
            let lifetime = connectionLifetime
            Task { [weak self] in try? await Task.sleep(nanoseconds: UInt64(lifetime * 1_000_000_000)); self?.remove(id) }
        }
    }

    private func receive(_ id: UUID) {
        guard let connection = connections[id] else { return }
        var chunk = [UInt8](repeating: 0, count: 65536), done = false
        while true {
            let n = read(connection.fd, &chunk, chunk.count)
            if n > 0 { connection.buffer.append(contentsOf: chunk[0..<n]); continue }
            if n < 0, errno == EINTR { continue }
            if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) { done = true }
            break
        }
        switch parse(connection.buffer) {
        case .invalid: remove(id)
        case .request(let target, let operation, let body):
            connection.source?.cancel(); connection.source = nil; connection.buffer = Data()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let answer = await self.handle(target, operation, body)
                self.respond(answer, id: id)
            }
        case .incomplete: if done { remove(id) }
        }
    }

    private func respond(_ reply: TransportReply, id: UUID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.source?.cancel(); connection.source = nil
        guard let bytes = ClaudeTransport.response(reply) else { _ = Self.closeFD(connection.fd); return }
        // Answers can be megabytes; write them off the main thread, then close.
        let fd = connection.fd
        DispatchQueue.global().async {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { raw in Self.writeFD(fd, raw.baseAddress! + offset, raw.count - offset) }
                if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { break }
            }
            _ = Self.closeFD(fd)
        }
    }

    private func remove(_ id: UUID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        if let source = connection.source { source.setCancelHandler { _ = Self.closeFD(connection.fd) }; source.cancel() }
        else { _ = Self.closeFD(connection.fd) }
    }

    nonisolated private static func closeFD(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return posixClose(fd)
        #endif
    }
    nonisolated private static func writeFD(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buffer, count)
        #else
        return posixSend(fd, buffer, count, Int32(MSG_NOSIGNAL))
        #endif
    }
}
