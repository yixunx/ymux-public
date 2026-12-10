import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// This user's passwd entry, read with `getpwuid_r` into a buffer of its own. `getpwuid`
/// shares one static buffer between callers, and the `gh` polls call this from several
/// threads at once; on musl (the static ymuxd) that buffer is reallocated and freed as it's
/// read, so two at once can corrupt the heap and crash the server later (#429).
public struct UserAccount: Equatable, Sendable {
    public var name: String?
    public var home: String?
    public var shell: String?

    public static func current() -> UserAccount? {
        var size = 4096
        while size <= 1 << 20 {
            var entry = passwd()
            var found: UnsafeMutablePointer<passwd>?
            let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: size)
            defer { buffer.deallocate() }
            let status = getpwuid_r(getuid(), &entry, buffer, size, &found)
            if status == ERANGE { size *= 4; continue }
            guard status == 0, found != nil else { return nil }
            // The entry's strings are in `buffer`.
            return UserAccount(name: entry.pw_name.map { String(cString: $0) }, home: entry.pw_dir.map { String(cString: $0) }, shell: entry.pw_shell.map { String(cString: $0) })
        }
        return nil
    }
}
