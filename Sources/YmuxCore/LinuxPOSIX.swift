#if os(Linux)
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// LINUX ONLY: POSIX names that macOS's Darwin module has and Swift's Linux libc modules
// don't. Two libcs: glibc (the Swift toolchain images, `swift test` on Linux) and musl
// (the static Linux SDK that builds `ymuxd`, docs/ymuxd.md). A static musl binary has no
// dynamic loader, so nothing here may look a function up with dlsym there.

/// The libc calls types with methods of the same name (`close`, `write`) reach by module.
#if canImport(Glibc)
func posixClose(_ fd: Int32) -> Int32 { Glibc.close(fd) }
func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int { Glibc.write(fd, buffer, count) }
func posixRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { Glibc.read(fd, buffer, count) }
func posixSend(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32) -> Int { Glibc.send(fd, buffer, count, flags) }
func posixBind(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ size: socklen_t) -> Int32 { Glibc.bind(fd, address, size) }
func posixConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ size: socklen_t) -> Int32 { Glibc.connect(fd, address, size) }
#else
func posixClose(_ fd: Int32) -> Int32 { Musl.close(fd) }
func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int { Musl.write(fd, buffer, count) }
func posixRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { Musl.read(fd, buffer, count) }
func posixSend(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32) -> Int { Musl.send(fd, buffer, count, flags) }
func posixBind(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ size: socklen_t) -> Int32 { Musl.bind(fd, address, size) }
func posixConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ size: socklen_t) -> Int32 { Musl.connect(fd, address, size) }
#endif

#if canImport(Glibc)

/// <fnmatch.h> defines it only with _GNU_SOURCE.
let FNM_CASEFOLD: Int32 = 1 << 4

/// Glibc imports it as an enum case; Darwin as the Int32 that `socket(2)` takes.
let SOCK_STREAM = Int32(Glibc.SOCK_STREAM.rawValue)

/// Linux's `struct ucred`, which <sys/socket.h> declares only with _GNU_SOURCE.
private struct PeerCredentials { var pid: pid_t = 0; var uid: uid_t = 0; var gid: gid_t = 0 }

/// BSD's getpeereid(3), from Linux's SO_PEERCRED.
func getpeereid(_ fd: Int32, _ uid: UnsafeMutablePointer<uid_t>, _ gid: UnsafeMutablePointer<gid_t>) -> Int32 {
    var credentials = PeerCredentials()
    var size = socklen_t(MemoryLayout<PeerCredentials>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0 else { return -1 }
    uid.pointee = credentials.uid
    gid.pointee = credentials.gid
    return 0
}
/// The process that connected a Unix socket; 0 if it's outside this container.
func peerPID(_ fd: Int32) -> pid_t? {
    var credentials = PeerCredentials()
    var size = socklen_t(MemoryLayout<PeerCredentials>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0, credentials.pid >= 0 else { return nil }
    return credentials.pid
}

/// The pseudo-terminal calls, which <stdlib.h> declares only with _XOPEN_SOURCE.
private func libc<T>(_ name: String, _ type: T.Type) -> T? { dlsym(nil, name).map { unsafeBitCast($0, to: type) } }
func posix_openpt(_ flags: Int32) -> Int32 { libc("posix_openpt", (@convention(c) (Int32) -> Int32).self)?(flags) ?? -1 }
func grantpt(_ fd: Int32) -> Int32 { libc("grantpt", (@convention(c) (Int32) -> Int32).self)?(fd) ?? -1 }
func unlockpt(_ fd: Int32) -> Int32 { libc("unlockpt", (@convention(c) (Int32) -> Int32).self)?(fd) ?? -1 }
func ptsname(_ fd: Int32) -> UnsafeMutablePointer<CChar>? { libc("ptsname", (@convention(c) (Int32) -> UnsafeMutablePointer<CChar>?).self)?(fd) ?? nil }

/// Darwin's `siginfo_t.si_pid`; glibc keeps it in a union.
extension siginfo_t {
    var si_pid: pid_t { _sifields._sigchld.si_pid }
}

#else
/// musl declares these (it defaults to _BSD_SOURCE and _XOPEN_SOURCE) except what's below.
private struct PeerCredentials { var pid: pid_t = 0; var uid: uid_t = 0; var gid: gid_t = 0 }
func getpeereid(_ fd: Int32, _ uid: UnsafeMutablePointer<uid_t>, _ gid: UnsafeMutablePointer<gid_t>) -> Int32 {
    var credentials = PeerCredentials()
    var size = socklen_t(MemoryLayout<PeerCredentials>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0 else { return -1 }
    uid.pointee = credentials.uid
    gid.pointee = credentials.gid
    return 0
}
/// The process that connected a Unix socket; 0 if it's outside this container.
func peerPID(_ fd: Int32) -> pid_t? {
    var credentials = PeerCredentials()
    var size = socklen_t(MemoryLayout<PeerCredentials>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0, credentials.pid >= 0 else { return nil }
    return credentials.pid
}
/// musl's `si_pid` is a macro into its unions.
extension siginfo_t {
    var si_pid: pid_t { __si_fields.__si_common.__first.__piduid.si_pid }
}
#endif

/// Linux has neither F_SETNOSIGPIPE nor SO_NOSIGPIPE, so a write to a pipe whose
/// reader has gone would kill the process. Ignoring SIGPIPE (once, process-wide)
/// makes such writes return EPIPE instead, as they do on macOS.
let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN); return () }()

/// posix_spawn with what the macOS call sites get from POSIX_SPAWN_CLOEXEC_DEFAULT and
/// posix_spawn_file_actions_addinherit_np: the child keeps only descriptors 0, 1 and 2,
/// set up from `stdio`, so it can't hold the app's other pipes open. Needs glibc 2.34
/// (posix_spawn_file_actions_addclosefrom_np); returns ENOSYS without it.
enum LinuxSpawn {
    enum Descriptor { case dup(Int32), open(String, Int32) }

    static func spawn(_ pid: inout pid_t, _ path: String, argv: [UnsafeMutablePointer<CChar>?], envp: [UnsafeMutablePointer<CChar>?],
                      stdio: [Descriptor], directory: String? = nil, resetSignals: Bool) -> Int32 {
        // These are glibc extensions that Swift's Glibc module doesn't declare.
        guard let addclosefrom = function("posix_spawn_file_actions_addclosefrom_np", as: (@convention(c) (UnsafeMutablePointer<posix_spawn_file_actions_t>, Int32) -> Int32).self),
              let addchdir = function("posix_spawn_file_actions_addchdir_np", as: (@convention(c) (UnsafeMutablePointer<posix_spawn_file_actions_t>, UnsafePointer<CChar>) -> Int32).self)
        else { return ENOSYS }
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        for (fd, descriptor) in stdio.enumerated() {
            switch descriptor {
            case .dup(let source): posix_spawn_file_actions_adddup2(&actions, source, Int32(fd))
            case .open(let file, let flags): posix_spawn_file_actions_addopen(&actions, Int32(fd), file, flags, 0)
            }
        }
        if let directory { _ = addchdir(&actions, directory) }
        _ = addclosefrom(&actions, 3)
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(resetSignals ? POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK : POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        if resetSignals {
            var none = sigset_t(), all = sigset_t()
            sigemptyset(&none); sigfillset(&all)
            posix_spawnattr_setsigmask(&attributes, &none); posix_spawnattr_setsigdefault(&attributes, &all)
        }
        return posix_spawn(&pid, path, &actions, &attributes, argv, envp)
    }

    /// glibc's POSIX_SPAWN_SETSID (spawn.h declares it only with _GNU_SOURCE).
    static let setsid: Int32 = 0x80
    static func addChdir(_ actions: inout posix_spawn_file_actions_t, _ path: String) -> Bool {
        guard let add = function("posix_spawn_file_actions_addchdir_np", as: (@convention(c) (UnsafeMutablePointer<posix_spawn_file_actions_t>, UnsafePointer<CChar>) -> Int32).self) else { return false }
        return add(&actions, path) == 0
    }
    static func addCloseFrom(_ actions: inout posix_spawn_file_actions_t, _ fd: Int32) -> Bool {
        guard let add = function("posix_spawn_file_actions_addclosefrom_np", as: (@convention(c) (UnsafeMutablePointer<posix_spawn_file_actions_t>, Int32) -> Int32).self) else { return false }
        return add(&actions, fd) == 0
    }
    #if canImport(Glibc)
    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let symbol = dlsym(nil, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }
    #else
    /// musl declares addchdir_np; it has no addclosefrom_np, so each descriptor from 3
    /// up that's open now gets a close action (musl ignores one that fails).
    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        switch name {
        case "posix_spawn_file_actions_addchdir_np":
            let add: @convention(c) (UnsafeMutablePointer<posix_spawn_file_actions_t>, UnsafePointer<CChar>) -> Int32 = { posix_spawn_file_actions_addchdir_np($0, $1) }
            return unsafeBitCast(add, to: type)
        case "posix_spawn_file_actions_addclosefrom_np":
            let add: @convention(c) (UnsafeMutablePointer<posix_spawn_file_actions_t>, Int32) -> Int32 = { actions, lowest in
                for fd in muslOpenDescriptors() where fd >= lowest { _ = posix_spawn_file_actions_addclose(actions, fd) }
                return 0
            }
            return unsafeBitCast(add, to: type)
        default: return nil
        }
    }
    #endif
}
#if !canImport(Glibc)
/// The descriptors open now (for LinuxSpawn's close actions on musl).
private func muslOpenDescriptors() -> [Int32] {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd") else {
        return Array(0..<Int32(min(sysconf(Int32(_SC_OPEN_MAX)), 4096)))
    }
    return names.compactMap { Int32($0) }
}
#endif
#endif
