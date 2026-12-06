import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A WebSocket server for loopback clients on POSIX sockets: the Codex terminal relay's
/// listener on Linux (`ymuxd`, `TerminalRelay`), where Network.framework isn't available.
///
/// It listens on 127.0.0.1 at a free port. Each connection's opening handshake runs off
/// the main thread, for at most `handshakeTimeout`, with at most `maxHandshakes` at once
/// (more are closed at once); one that `authorize` accepts becomes a `LoopbackWebSocket`
/// in the server role, which reads and writes on its own queues and is handed to
/// `onConnection` on the main actor. Stopping closes the listener and any connection
/// still in its handshake; accepted ones are the receiver's to close. It builds on macOS
/// too, so the tests cover it there; the Mac app's relay keeps its Network.framework one.
@MainActor final class LoopbackWebSocketServer {
    let port: UInt16
    let maximumMessageSize: Int
    var handshakeTimeout: TimeInterval = 10
    var maxHandshakes = 16
    /// An accepted connection; the receiver reads it and closes it.
    var onConnection: ((LoopbackWebSocket) -> Void)?
    private let listener: Int32
    private let authorize: @Sendable ([String: String]) -> Bool
    private var acceptSource: DispatchSourceRead?
    private var handshakes = 0
    private var stopped = false

    /// `authorize` sees each request's headers, names lowercased, off the main thread.
    init(maximumMessageSize: Int = rpcMaximumMessageSize, authorize: @escaping @Sendable ([String: String]) -> Bool) throws {
        (listener, port) = try LoopbackListener.open(for: "the Codex terminal")
        self.maximumMessageSize = maximumMessageSize
        self.authorize = authorize
    }

    func start() {
        guard acceptSource == nil, !stopped else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptAll() } }
        source.setCancelHandler { [listener] in LoopbackListener.close(listener) }
        acceptSource = source
        source.resume()
    }
    func stop() {
        guard !stopped else { return }
        stopped = true
        if let acceptSource { acceptSource.cancel(); self.acceptSource = nil } else { LoopbackListener.close(listener) }
    }
    deinit {
        guard !stopped else { return }
        if let acceptSource { acceptSource.cancel() } else { LoopbackListener.close(listener) }
    }

    private func acceptAll() {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            guard handshakes < maxHandshakes else { LoopbackListener.close(fd); continue }
            handshakes += 1
            let limit = maximumMessageSize, timeout = handshakeTimeout, authorize = self.authorize
            DispatchQueue.global().async { [weak self] in
                let socket = try? LoopbackWebSocket.serve(fd, maximumMessageSize: limit, timeout: timeout, authorize: authorize)
                Task { @MainActor [weak self] in
                    guard let self else { socket?.close(); return }
                    self.handshakes -= 1
                    guard let socket else { return }
                    if self.stopped { socket.close() } else { self.onConnection?(socket) }
                }
            }
        }
    }
}

/// A listening TCP socket on 127.0.0.1 at a free port, nonblocking and close-on-exec:
/// the POSIX loopback servers' (`LoopbackHTTPServer`, `LoopbackWebSocketServer`).
enum LoopbackListener {
    /// `owner` names the listener in errors ("Claude", "the Codex terminal").
    static func open(for owner: String) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw YmuxError.message("Can't open \(owner)'s loopback socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        guard bound == 0, listen(fd, 128) == 0 else {
            let reason = String(cString: strerror(errno)); close(fd)
            throw YmuxError.message("Can't listen for \(owner) on 127.0.0.1: \(reason)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return (fd, UInt16(bigEndian: address.sin_port))
    }
    static func close(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = posixClose(fd)
        #endif
    }
}
