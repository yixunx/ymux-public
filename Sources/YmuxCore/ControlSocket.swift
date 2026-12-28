import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A local endpoint for tools outside ymux, such as an Alfred workflow or a shell
/// script (#218). It is a Unix domain socket in the data directory, readable and
/// writable only by the user, and it also checks that each caller runs as the same
/// user. A request is one line of JSON; the reply is one line of JSON.
///
/// The app binary is its own client: `ymux --message-manager "text"`.
public final class ControlSocket: @unchecked Sendable {
    public static let fileName = "control.sock"
    /// Messages are sent to agents, so keep a request to what a message needs.
    public static let maxRequestBytes = 256 * 1024
    public typealias Handler = @Sendable (Object) async -> Object

    private let path: String
    private let fd: Int32
    private let handler: Handler
    private let queue = DispatchQueue(label: "ymux.control-socket")
    private var source: DispatchSourceRead?

    /// Binds `<directory>/control.sock`, replacing a leftover file from an earlier
    /// run. The data directory lock already ensures one app per directory.
    public init(directory: URL, handler: @escaping Handler) throws {
        path = directory.appendingPathComponent(Self.fileName).path
        self.handler = handler
        var address = try Self.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw YmuxError.message("Cannot create the control socket: \(String(cString: strerror(errno)))") }
        unlink(path)
        // Created with no permissions for others, then set to owner-only.
        let mask = umask(0o177)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(mask)
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let message = String(cString: strerror(errno)); close(fd)
            throw YmuxError.message("Cannot open the control socket at \(path): \(message)")
        }
        self.fd = fd
    }
    public func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.setCancelHandler { [fd, path] in close(fd); unlink(path) }
        self.source = source
        source.resume()
    }
    /// Stops listening and removes the socket file. Keeps `source`, whose cancel handler closes
    /// `fd`: without it, `deinit` would close that number again, which may be another file's by then.
    public func stop() { source?.cancel() }
    deinit { if let source { source.cancel() } else { close(fd) } }

    private func acceptOne() {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // Only the user's own processes; the file mode already says so.
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); return }
        let handler = self.handler
        Thread.detachNewThread {
            let reply: Object
            switch Self.readLine(client) {
            case .success(let line):
                if let request = (try? JSONSerialization.jsonObject(with: line)) as? Object {
                    let box = ReplyBox()
                    let done = DispatchSemaphore(value: 0)
                    Task { box.value = await handler(request); done.signal() }
                    done.wait()
                    reply = box.value
                } else { reply = ["ok": false, "error": "The request isn't a JSON object"] }
            case .failure(let error): reply = ["ok": false, "error": error.localizedDescription]
            }
            Self.writeLine(client, reply)
            close(client)
        }
    }
    private final class ReplyBox: @unchecked Sendable { var value: Object = [:] }

    // MARK: Client

    /// Sends one request to the app using `directory` and returns its reply.
    public static func request(_ object: Object, directory: URL, timeout: TimeInterval = 60) throws -> Object {
        let path = directory.appendingPathComponent(fileName).path
        var address = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw YmuxError.message("Cannot create a socket: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else {
            throw YmuxError.message(errno == ENOENT || errno == ECONNREFUSED ? "ymux isn't running (no control socket at \(path))" : "Cannot reach ymux at \(path): \(String(cString: strerror(errno)))")
        }
        writeLine(fd, object)
        let line = try readLine(fd).get()
        guard let reply = (try? JSONSerialization.jsonObject(with: line)) as? Object else { throw YmuxError.message("ymux sent an unreadable reply") }
        return reply
    }

    // MARK: Framing

    private static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw YmuxError.message("The control socket path is too long (\(bytes.count) bytes, limit \(capacity - 1)): \(path)") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }
    private static func readLine(_ fd: Int32) -> Result<Data, Error> {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { return .failure(YmuxError.message(errno == EAGAIN ? "Timed out waiting for the request" : String(cString: strerror(errno)))) }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if let newline = data.firstIndex(of: 10) { return .success(data[..<newline]) }
            if data.count > maxRequestBytes { return .failure(YmuxError.message("The request is larger than \(maxRequestBytes / 1024) KB")) }
        }
        return data.isEmpty ? .failure(YmuxError.message("The connection closed without a request")) : .success(data)
    }
    private static func writeLine(_ fd: Int32, _ object: Object) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                #if canImport(Darwin)
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                #else
                // Linux has no SO_NOSIGPIPE: a peer that closed early must not raise SIGPIPE.
                let n = send(fd, raw.baseAddress! + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if n <= 0 { return }
                offset += n
            }
        }
    }
}

extension Coordinator {
    /// Sends the user's message to the goal manager, as its page does: a new turn when
    /// it's idle, a steer while it's working. Returns "sent" or "steered".
    /// The message is recorded in the goal manager's discussion (#280), with `entryID`
    /// when given (the host API's request ID); it's taken back if it never reached the manager.
    @discardableResult
    public func messageGoalManager(_ text: String) async throws -> String { try await messageGoalManager(text, entryID: nil) }
    @discardableResult
    public func messageGoalManager(_ text: String, conversationID: String?) async throws -> String { try await messageGoalManager(text, entryID: nil, conversationID: conversationID) }
    @discardableResult
    public func messageGoalManager(_ text: String, entryID: String?, conversationID: String? = nil) async throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw YmuxError.message("The message is empty") }
        guard text.count <= 32000 else { throw YmuxError.message("The message is too long: at most 32,000 characters") }
        guard let selected = view.goalManager(conversationID) else { throw YmuxError.message("There's no goal manager. Set one up in ymux first.") }
        let manager = try await startManagerIfNeeded(selected)
        guard canStartWork(provider: manager.provider) else { throw YmuxError.message("The goal manager can't take messages right now (\(connectionStatus))") }
        let entry = recordDiscussionUserMessage(manager.id, text: text, entryID: entryID)
        // The discussion keeps the user's text; the manager also gets its files' paths (#325).
        let delivered = discussionDelivery(manager.id, text: text)
        return try await deliveringDiscussionEntry(entry, to: manager.id) {
            if self.state.sessions.first(where: { $0.id == manager.id })?.activeTurn != nil {
                try await self.steer(manager.id, text: delivered); return "steered"
            }
            try await self.send(manager.id, text: delivered); return "sent"
        }
    }
    /// Answers one control-socket request (#218).
    public func handleControlRequest(_ request: Object) async -> Object {
        switch request["command"] as? String {
        case "message-manager":
            guard let text = request["text"] as? String else { return ["ok": false, "error": "Missing text"] }
            if let id = request["conversationID"], !(id is String) { return ["ok": false, "error": "Invalid conversationID"] }
            do { return ["ok": true, "result": try await messageGoalManager(text, conversationID: request["conversationID"] as? String)] }
            catch { return ["ok": false, "error": error.localizedDescription] }
        case let other:
            return ["ok": false, "error": "Unknown command \(other ?? "(none)"); supported: message-manager"]
        }
    }
}
