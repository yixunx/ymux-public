import Foundation

/// pi's SessionManager folder encoding and JSONL header (verified on 1.5.2; 0.84.3 used the same).
/// Only the header's cwd changes on a move; native entries (including 1.5's system
/// message) retain their IDs, parent links, version and contents.
enum PiNativeSession {
    struct Location: Sendable {
        var root: URL
        var scoped = true
        var agentDirectory: URL?
        var home = NSHomeDirectory()
        func folder(cwd: String) -> URL {
            let cwd = GoalMoveGit.realPath(cwd)
            if let agentDirectory {
                // Pi merges project settings over global settings before session selection.
                var configured: String?
                for file in [agentDirectory.appendingPathComponent("settings.json"), URL(fileURLWithPath: cwd).appendingPathComponent(".pi/settings.json")] {
                    if let data = try? Data(contentsOf: file), let value = try? JSONSerialization.jsonObject(with: data) as? Object,
                       let path = value["sessionDir"] as? String { configured = path }
                }
                if let path = configured, !path.isEmpty {
                    let expanded = path.hasPrefix("~/") ? home + path.dropFirst() : path
                    return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL
                }
            }
            return scoped ? root.appendingPathComponent(PiNativeSession.folderName(cwd)) : root
        }
    }
    static func location(environment: [String: String], home: String = NSHomeDirectory()) -> Location {
        func expanded(_ path: String) -> URL { URL(fileURLWithPath: path.hasPrefix("~/") ? home + path.dropFirst() : path).standardizedFileURL }
        if let custom = environment["PI_CODING_AGENT_SESSION_DIR"], !custom.isEmpty { return Location(root: expanded(custom), scoped: false) }
        let agent = environment["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.pi/agent"
        return Location(root: expanded(agent).appendingPathComponent("sessions"), agentDirectory: expanded(agent), home: home)
    }
    static func folderName(_ cwd: String) -> String {
        var path = cwd
        if path.first == "/" || path.first == "\\" { path.removeFirst() }
        return "--" + path.map { "/\\:".contains($0) ? "-" : String($0) }.joined() + "--"
    }
    static func header(_ data: Data, threadID: String) throws -> Object {
        guard UUID(uuidString: threadID) != nil, let line = data.split(separator: 10, maxSplits: 1).first,
              let header = try JSONSerialization.jsonObject(with: Data(line)) as? Object,
              string(header["type"]) == "session", string(header["id"]) == threadID,
              !string(header["cwd"]).isEmpty else { throw YmuxError.message("Pi's native session header doesn't match this conversation") }
        return header
    }
    static func find(_ threadID: String, cwd: String, location: Location, reported: String? = nil) -> URL? {
        func matches(_ url: URL) -> Bool {
            guard url.pathExtension == "jsonl", let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true,
                  let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 65536), let h = try? header(data, threadID: threadID) else { return false }
            return GoalMoveGit.realPath(string(h["cwd"])) == GoalMoveGit.realPath(cwd)
        }
        if let reported, reported.hasPrefix("/") { let url = URL(fileURLWithPath: reported); if matches(url) { return url } }
        let folder = location.folder(cwd: cwd)
        return (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]))?.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).first { matches($0) }
    }
    static func moved(_ data: Data, threadID: String, cwd: String) throws -> Data {
        var h = try header(data, threadID: threadID); h["cwd"] = cwd
        var result = try JSONSerialization.data(withJSONObject: h, options: [.sortedKeys]); result.append(10)
        if let newline = data.firstIndex(of: 10) { result.append(data.suffix(from: data.index(after: newline))) }
        return result
    }
    static func fileName(_ data: Data, threadID: String) throws -> String {
        let h = try header(data, threadID: threadID), timestamp = string(h["timestamp"])
        guard !timestamp.isEmpty, timestamp.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-:.".contains($0)) }) else { throw YmuxError.message("Pi's session timestamp is invalid") }
        return timestamp.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ".", with: "-") + "_" + threadID + ".jsonl"
    }
    /// SessionManager._buildIndex selects the last entry as leaf; getBranch follows
    /// parentId to the root. Reconstruct that active branch, not discarded forks.
    static func checkpoint(_ data: Data, threadID: String) throws -> Object {
        _ = try header(data, threadID: threadID)
        guard data.count <= 64 * 1024 * 1024 else { throw YmuxError.message("Pi's visible move checkpoint exceeds 64 MiB") }
        var entries: [String: Object] = [:], leaf = ""
        for line in data.split(separator: 10).dropFirst() {
            guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? Object else { throw YmuxError.message("Invalid Pi session entry") }
            let id = string(row["id"]); guard !id.isEmpty else { continue }; entries[id] = row; leaf = id
        }
        var branch: [Object] = [], visited: Set<String> = []
        while !leaf.isEmpty {
            guard visited.insert(leaf).inserted, let row = entries[leaf] else { throw YmuxError.message("Pi's active branch is incomplete") }
            branch.append(row); leaf = string(row["parentId"])
        }
        return try PiCheckpoint.conversation(["threadId": threadID, "entries": Array(branch.reversed())])
    }
}

extension Coordinator {
    var piSessionLocation: PiNativeSession.Location { PiNativeSession.location(environment: terminalEnvironment ?? ProcessInfo.processInfo.environment) }
}
