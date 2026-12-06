import Foundation
import Darwin

/// Installation moves the previous app bundle into `replaced-bundles` instead of deleting
/// it (scripts/distribute.py). A process whose bundle was deleted has no executable path, so
/// TCC cannot identify the app and denies Documents access to everything it hosts until a
/// restart. The installer and the next launch delete bundles no process runs from.
public enum ReplacedBundles {
    public static let directoryName = "replaced-bundles"

    /// The current executable path of a process. A renamed bundle's process reports its new path;
    /// a deleted one reports none.
    public static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))  // PROC_PIDPATHINFO_MAXSIZE
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// Current executable paths of all visible processes.
    public static func runningExecutables() -> Set<String> {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 256)
        let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return Set(pids.prefix(Int(max(found, 0))).filter { $0 > 0 }.compactMap(executablePath))
    }

    /// Deletes the replaced bundles in `root` that no running process executes from and returns them.
    @discardableResult
    public static func prune(_ root: URL, executables: Set<String>? = nil) -> [URL] {
        let running = executables ?? runningExecutables()
        // This process is always running, so an empty list means the lookup failed: keep everything.
        guard !running.isEmpty, let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return entries.filter { entry in
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            let prefix = entry.resolvingSymlinksInPath().path + "/"
            return !running.contains { $0.hasPrefix(prefix) } && (try? FileManager.default.removeItem(at: entry)) != nil
        }
    }
}
