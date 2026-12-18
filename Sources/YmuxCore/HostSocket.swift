import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The host API's Unix socket on a server (`ymuxd`, docs/ymuxd.md): owner-only, in an
/// owner-only data directory, and each caller must run as the same user. Every accepted
/// connection is a host API connection (`StreamHostConnection`); `ymuxd connect` bridges
/// an SSH session's stdin and stdout to it.
public final class HostSocket: @unchecked Sendable {
    public let path: String
    private let fd: Int32
    private let queue = DispatchQueue(label: "ymux.host-socket")
    private var source: DispatchSourceRead?

    /// Binds `path`, replacing a leftover file; the caller holds the lock that makes it
    /// the only server for this data directory.
    public init(path: String) throws {
        self.path = path
        var address = try Self.address(path)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM), 0)
        guard fd >= 0 else { throw YmuxError.message("Can't create the host socket: \(String(cString: strerror(errno)))") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        unlink(path)
        let mask = umask(0o177)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(mask)
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno)); Self.closeFD(fd)
            throw YmuxError.message("Can't listen on \(path): \(message)")
        }
        self.fd = fd
    }

    /// Calls `accepted` with each connection from the same user, on a background queue, and with
    /// the process at its other end, that one's parent, and so on: empty if the process has gone,
    /// and `[0]` if it's outside this one's container, where a process has no number here.
    public func start(_ accepted: @escaping @Sendable (Int32, [pid_t]) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [fd] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { Self.closeFD(client); return }
            let peer = peerPID(client).flatMap { $0 == 0 || AgentProcess.startToken($0) != nil ? $0 : nil }
            accepted(client, peer.map(AgentProcess.ancestry) ?? [])
        }
        source.setCancelHandler { [fd, path] in Self.closeFD(fd); unlink(path) }
        self.source = source
        source.resume()
    }
    /// Stops listening and removes the socket file.
    public func stop() { source?.cancel(); source = nil }

    /// Connects to the server at `path`.
    public static func dial(_ path: String) throws -> Int32 {
        var address = try address(path)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM), 0)
        guard fd >= 0 else { throw YmuxError.message("Can't create a socket: \(String(cString: strerror(errno)))") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else {
            let code = errno; closeFD(fd)
            throw YmuxError.message(code == ENOENT || code == ECONNREFUSED ? "ymuxd isn't running (nothing at \(path))" : "Can't reach ymuxd at \(path): \(String(cString: strerror(code)))")
        }
        return fd
    }

    /// Copies bytes from `input` to the socket and from the socket to `output` until the
    /// server closes the connection. When `input` ends (the SSH session went away) the
    /// socket's sending side is shut, so the server ends the connection too. Returns
    /// when the socket's side has ended; closes `socket`.
    public static func bridge(socket: Int32, input: Int32, output: Int32) {
        #if os(Linux)
        _ = ignoreBrokenPipes
        #else
        var on: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        #endif
        let upstream = Thread {
            if !copy(from: input, to: socket) { _ = shutdown(socket, Int32(SHUT_RDWR)); return }
            _ = shutdown(socket, Int32(SHUT_WR))
        }
        upstream.start()
        _ = copy(from: socket, to: output)
        // The reading thread may be blocked on stdin; the process ends it, as `ymuxd connect` exits next.
        closeFD(socket)
    }

    /// Copies until `source` ends; false if a write failed.
    @discardableResult static func copy(from source: Int32, to target: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(source, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return true }
            var offset = 0
            while offset < n {
                let written = buffer.withUnsafeBytes { raw in write(target, raw.baseAddress! + offset, n - offset) }
                if written > 0 { offset += written } else if written < 0 && errno == EINTR { continue } else { return false }
            }
        }
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw YmuxError.message("The socket path is too long (\(bytes.count) bytes, limit \(capacity - 1)): \(path)") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }
    static func closeFD(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = posixClose(fd)
        #endif
    }
}

extension HostCaller {
    /// Who is at the other end of a server's socket. Agents run as the same user, so the socket's
    /// owner doesn't tell them from the person: what this server started, directly or through its
    /// Codex host, is an agent's. A process that has gone can't be told, so it doesn't count as the
    /// user. This stops an agent that simply runs `ymuxd connect`. It doesn't stop one that makes its
    /// process look unrelated first (docs/architecture.md, "Allowing a denied call").
    public static func atSocket(_ ancestry: [pid_t], server: pid_t = getpid(), codexHost: pid_t?, identity: String?) -> HostCaller {
        // A server that is its container's first process is the ancestor of every process there, so that says nothing.
        let agent = ancestry.isEmpty || server > 1 && ancestry.dropFirst().contains(server) || codexHost.map(ancestry.contains) == true
        return HostCaller(kind: agent ? .agent : .human, transport: "ymuxd", identity: identity)
    }
}

#if canImport(Darwin)
/// The process that connected a Unix socket; 0 if it's outside this container (Linux).
func peerPID(_ fd: Int32) -> pid_t? {
    var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
    return pid
}
#endif

/// What a server host tells its agents (`Coordinator.nodePreamble`), and where it keeps things.
public enum ServerNode {
    /// Added after every agent's instructions on a server host: the agent isn't on the
    /// owner's Mac, so paths from the Mac don't exist, the project files are this
    /// server's copy, and the goal is the record the owner reads (023, "代码和项目文件").
    public static func preamble(hostName: String, projectsFolder: String) -> String {
        """
        <ymux_node>
        You are running on the Linux server "\(hostName)" through ymuxd, not on the owner's Mac. The owner reaches this server from their Mac's ymux over SSH.
        - Paths in your global or user instructions that point at the Mac (/Users/..., $OBSIDIAN_ROOT, $GIT_ROOT and similar) don't exist here. Don't create them; use this machine's folders, and say so if an instruction can't be followed here.
        - This server's ymux projects are in \(projectsFolder). Their files (PROJECT.md, LOGS.md, AGENTS.md, CLAUDE.md) are this server's own copy: they can be older than the Mac's, and changes you make here don't reach the Mac by themselves.
        - The goal discussion and the goal's completion evidence are the only reliable record the owner sees. Post progress and outcomes there, and name files by their path on this server.
        - If you lead a goal and one step can only be done from the owner's Mac (a portal or service this server can't reach, say), ask for it with ymux_request_local_task if you have that tool, rather than asking the owner to do it by hand: they approve it on the Mac and a local agent does it. If you change approach or no longer need a requested step, withdraw it with ymux_cancel_local_task if you have that tool.
        </ymux_node>
        """
    }

    /// Starts `executable` in a session of its own, with stdin from /dev/null and output
    /// appended to `log`, keeping no other descriptor: it outlives the SSH command or
    /// startup hook that started it, which doesn't wait for its output to end.
    ///
    /// `argv0` is the name it gets (`executable` by default; the supervisor starts `/proc/self/exe`
    /// under its own path), and `environment` is added to this process's.
    public static func spawnDetached(_ executable: String, arguments: [String], log: String, argv0: String? = nil, environment: [String: String] = [:]) throws -> pid_t {
        let argv = ([argv0 ?? executable] + arguments).map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.merging(environment) { $1 }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t(), attributes = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none); sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none); posix_spawnattr_setsigdefault(&attributes, &all)
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        guard LinuxSpawn.addCloseFrom(&actions, 3) else { throw YmuxError.message("This libc can't start a process without its descriptors (needs glibc 2.34 or musl)") }
        posix_spawnattr_setflags(&attributes, Int16(LinuxSpawn.setsid | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        #endif
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        guard status == 0 else { throw YmuxError.message("Can't start \(executable): \(String(cString: strerror(status)))") }
        return pid
    }
}
