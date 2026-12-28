import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The processes ymux started for an agent's conversation, so that a second one isn't
/// started while an earlier one is still exiting (#390). Claude Code and pi both accept
/// two processes on one conversation, and their histories then overwrite each other.
///
/// A backend's `stop` returns before the process is gone, and after a crash or a restart
/// ymux has no handle to it. So each process has a file in `<provider>/<session>/processes`
/// named `<connection folder>.<PID>`. A process ymux starts itself is identified by its PID
/// and start time (PIDs are reused). In Ghostty, the launch script writes the file with its
/// own PID and then becomes the agent (`exec`); there the file's date stands in for the
/// start time.
enum AgentProcess {
    static let folderName = "processes"

    /// Records that `pid` runs the conversation that connects through `prefix`'s folder.
    /// `prefix` is the record's path up to the PID.
    static func record(_ pid: pid_t, prefix: String) {
        guard pid > 1, let token = startToken(pid) else { return }
        let path = prefix + String(pid)
        // A launch script's own record stays: its date is the process's.
        guard !FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
    }

    struct Record {
        var file: URL
        /// The connection folder the process was started with.
        var connection: String
        var pid: pid_t
        /// Whether that very process still exists.
        var isRunning: Bool
    }
    static func records(in folder: URL) -> [Record] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.compactMap { file in
            let parts = file.lastPathComponent.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil, let pid = pid_t(parts[1]), pid > 1 else { return nil }
            return Record(file: file, connection: String(parts[0]), pid: pid, isRunning: isRunning(pid, recordedBy: file))
        }
    }
    private static func isRunning(_ pid: pid_t, recordedBy file: URL) -> Bool {
        // Not ours (EPERM) means the PID is another program's by now.
        guard kill(pid, 0) == 0, let token = startToken(pid) else { return false }
        guard let data = try? Data(contentsOf: file) else { return FileManager.default.fileExists(atPath: file.path) }
        let saved = String(decoding: data, as: UTF8.self)
        if !saved.isEmpty { return saved == token }
        guard let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
              let started = startDate(pid) else { return true }
        // The script wrote this as it started, so a process that began later reuses its PID.
        return started.timeIntervalSince(written) < 2
    }

    /// Whether `pid` is `ancestor` or was started, directly or not, by it.
    static func isDescendant(_ pid: pid_t, of ancestor: pid_t) -> Bool { ancestry(pid).contains(ancestor) }
    /// `pid`, the process that started it, and so on.
    static func ancestry(_ pid: pid_t) -> [pid_t] {
        var chain = [pid]
        while let last = chain.last, last > 1, let parent = parent(last), parent > 0, !chain.contains(parent) { chain.append(parent) }
        return chain
    }

    #if canImport(Darwin)
    private static func info(_ pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return info
    }
    /// What tells this process from a later one with the same PID; nil if it has ended.
    static func startToken(_ pid: pid_t) -> String? {
        guard let info = info(pid), info.kp_proc.p_stat != SZOMB else { return nil }
        let start = info.kp_proc.p_starttime
        return "\(start.tv_sec).\(start.tv_usec)"
    }
    static func startDate(_ pid: pid_t) -> Date? {
        info(pid).map { Date(timeIntervalSince1970: TimeInterval($0.kp_proc.p_starttime.tv_sec) + TimeInterval($0.kp_proc.p_starttime.tv_usec) / 1e6) }
    }
    static func parent(_ pid: pid_t) -> pid_t? { info(pid)?.kp_eproc.e_ppid }
    static var bootDate: Date? {
        var time = timeval(), size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
    }
    #else
    /// The fields of `/proc/<pid>/stat` after the program's name, which may hold anything.
    private static func stat(_ pid: pid_t) -> [Substring]? {
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/stat") else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let end = text.lastIndex(of: ")") else { return nil }
        let fields = text[text.index(after: end)...].split(separator: " ")
        return fields.count > 19 ? fields : nil
    }
    static func startToken(_ pid: pid_t) -> String? {
        guard let fields = stat(pid), fields[0] != "Z", fields[0] != "X" else { return nil }
        // Ticks since boot: unlike a date, they don't move when the clock is set.
        let boot = FileManager.default.contents(atPath: "/proc/sys/kernel/random/boot_id").map { String(decoding: $0, as: UTF8.self) } ?? ""
        return boot.trimmingCharacters(in: .whitespacesAndNewlines) + ":" + fields[19]
    }
    /// Only a launch script's record needs it, and ymux uses those on the Mac.
    static func startDate(_ pid: pid_t) -> Date? { nil }
    static func parent(_ pid: pid_t) -> pid_t? { stat(pid).flatMap { pid_t($0[1]) } }
    static var bootDate: Date? {
        guard let data = FileManager.default.contents(atPath: "/proc/stat") else { return nil }
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("btime ") }
        return line.flatMap { TimeInterval($0.dropFirst(6)) }.map(Date.init(timeIntervalSince1970:))
    }
    #endif
}

@MainActor extension Coordinator {
    func agentProcessFolder(_ session: Session) -> URL {
        directory.appendingPathComponent("\(session.provider.rawValue)/\(session.id)/\(AgentProcess.folderName)")
    }
    /// Where the process launched with this session's connection folder is recorded, up to its PID.
    func agentProcessPrefix(_ session: Session) -> String? {
        guard session.provider.terminalHosted, let connection = claudePlugins[session.id]?.lastPathComponent else { return nil }
        return agentProcessFolder(session).appendingPathComponent(connection + ".").path
    }
    /// The same, with the folder ready for a launch script to write to.
    func prepareAgentProcessRecord(_ session: Session) -> String? {
        guard let prefix = agentProcessPrefix(session) else { return nil }
        try? FileManager.default.createDirectory(at: agentProcessFolder(session), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return prefix
    }
    /// The PIDs of this session's agent processes that haven't exited, whoever stopped them.
    func runningAgentProcesses(_ session: Session) -> [pid_t] {
        AgentProcess.records(in: agentProcessFolder(session)).filter(\.isRunning).map(\.pid)
    }
    /// The plugin said which process it runs in (a wrapper script may start Claude Code as a
    /// child). It counts only below the process ymux started with this connection.
    func noteAgentProcess(_ session: Session, pid: Int) {
        guard let pid = pid_t(exactly: pid), pid > 1, let prefix = agentProcessPrefix(session) else { return }
        let connection = claudePlugins[session.id]?.lastPathComponent
        let started = AgentProcess.records(in: agentProcessFolder(session)).filter { $0.connection == connection && $0.isRunning }
        guard started.contains(where: { AgentProcess.isDescendant(pid, of: $0.pid) }) else { return }
        AgentProcess.record(pid, prefix: prefix)
    }
    /// Waits until this session's earlier agent process has exited, and says so when it doesn't
    /// in time. ymux neither kills it nor starts a second one on the same conversation (#390).
    func waitForEarlierAgentProcesses(_ id: String) async throws {
        let deadline = Date().addingTimeInterval(agentExitWait)
        while let session = state.sessions.first(where: { $0.id == id }), session.provider.terminalHosted {
            let running = runningAgentProcesses(session)
            if running.isEmpty { return }
            guard Date() < deadline else {
                let pids = running.map(String.init).joined(separator: ", ")
                throw YmuxError.message("\(session.provider.title)'s earlier process for \(session.title) (PID \(pids)) hasn't exited, so ymux didn't start another one on the same conversation. Wait for it to exit or quit it, then try again.")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Deletes connection folders no process can be using (each holds a copy of Claude Code's
    /// plugin types): one made before the computer last started, or whose every recorded process
    /// has ended. One with no record, for example an older version's, stays until a restart.
    /// Only at launch, before ymux starts any agent.
    func removeUnusedConnectionFolders() {
        let root = directory
        Task.detached(priority: .background) { Self.removeUnusedConnectionFolders(in: root, bootDate: AgentProcess.bootDate) }
    }
    nonisolated static func removeUnusedConnectionFolders(in directory: URL, bootDate: Date?) {
        let files = FileManager.default, keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .creationDateKey]
        for provider in [AgentProvider.claude, .pi, .agy] {
            for session in (try? files.contentsOfDirectory(at: directory.appendingPathComponent(provider.rawValue), includingPropertiesForKeys: nil)) ?? [] where UUID(uuidString: session.lastPathComponent) != nil {
                let entries = (try? files.contentsOfDirectory(at: session, includingPropertiesForKeys: Array(keys))) ?? []
                for folder in entries where UUID(uuidString: folder.lastPathComponent) != nil {
                    guard let values = try? folder.resourceValues(forKeys: keys), values.isDirectory == true, values.isSymbolicLink != true else { continue }
                    let used = AgentProcess.records(in: session.appendingPathComponent(AgentProcess.folderName)).filter { $0.connection == folder.lastPathComponent }
                    guard !used.contains(where: \.isRunning) else { continue }
                    // The clock may have been set since; a day is more than that ever moves it.
                    let dates = [values.contentModificationDate, values.creationDate].compactMap { $0 }
                    let beforeBoot = bootDate.map { boot in !dates.isEmpty && dates.allSatisfy { $0 < boot.addingTimeInterval(-86400) } } ?? false
                    guard !used.isEmpty || beforeBoot else { continue }
                    guard (try? files.removeItem(at: folder)) != nil else { continue }
                    for record in used { try? files.removeItem(at: record.file) }
                }
            }
        }
    }
}
