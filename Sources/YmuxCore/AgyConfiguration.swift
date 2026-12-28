import Foundation
#if os(macOS)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The same entries work for Dev and production. The helper path and the individual
/// connection are inherited only by this TUI and its --no-server children.
enum AgyConfiguration {
    static let hook = #"if [ -n "$YMUX_AGY_CONNECTION" ] && [ -x "$YMUX_AGY_HELPER" ]; then exec "$YMUX_AGY_HELPER" hook; else printf '{}\n'; fi"#
    static let server = #"if [ -n "$YMUX_AGY_CONNECTION" ] && [ -x "$YMUX_AGY_HELPER" ]; then exec "$YMUX_AGY_HELPER" mcp; fi"#
    static let status = #"exec "$YMUX_AGY_HELPER" agy-status"#

    // Commands and options can change between builds. The helper variable is
    // shared by Dev and production and distinguishes our entries from a namesake.
    private static func usesHelper(_ command: String) -> Bool {
        command.range(of: #"\$(?:YMUX_AGY_HELPER\b|\{YMUX_AGY_HELPER\})"#, options: .regularExpression) != nil
    }

    private static func ownsHooks(_ value: Any) -> Bool {
        guard let hooks = value as? [Object], !hooks.isEmpty else { return false }
        return hooks.allSatisfy { hook in
            if let group = hook["hooks"] { return hook["command"] == nil && ownsHooks(group) }
            guard let command = hook["command"] as? String else { return false }
            return usesHelper(command)
        }
    }

    static func install(in directory: URL, names: [String]) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Serialize concurrent launches on either host, without leaving a lock file.
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { throw YmuxError.message("Can't open the Antigravity config directory.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw YmuxError.message("Can't lock the Antigravity config directory.") }
        let command: Object = ["command": hook, "timeout": 5]
        // Observe calls for approval notices. Only role-checked ymux names
        // can receive auto_approve in agyRequest.
        let toolHooks: [Object] = [["matcher": ".*", "hooks": [command]]]
        let events: Object = ["SessionStart": [command], "PreInvocation": [command], "Stop": [command],
                              "PreToolUse": toolHooks, "PostToolUse": toolHooks]
        let tools = Dictionary(uniqueKeysWithValues: Set(names).map { ($0, ["eager": true]) })
        let mcp: Object = ["command": "/bin/sh", "args": ["-c", server], "timeoutSeconds": 86400, "tools": tools]
        // Validate both before writing either. An unrelated entry named ymux belongs to the user.
        var edits: [(URL, Data?, Data)] = []
        for (filename, entry) in [("hooks.json", events), ("mcp_config.json", mcp)] {
            let path = directory.appendingPathComponent(filename)
            guard (try? files.destinationOfSymbolicLink(atPath: path.path)) == nil else {
                throw YmuxError.message("Antigravity's \(filename) is a symbolic link. Check it before retrying.")
            }
            let original = files.fileExists(atPath: path.path) ? try Data(contentsOf: path) : nil
            var root: Object = [:]
            if let original, !original.allSatisfy({ [9, 10, 13, 32].contains($0) }) {
                guard let parsed = try? JSONSerialization.jsonObject(with: original) as? Object else {
                    throw YmuxError.message("Can't merge ymux into \(path.path). Fix its invalid JSON first.")
                }
                root = parsed
            }
            let hooks = filename == "hooks.json"
            guard var container = hooks ? root : (root["mcpServers"] ?? Object()) as? Object else {
                throw YmuxError.message("Expected an mcpServers object in \(path.path).")
            }
            var merged = entry
            if let existing = container["ymux"] {
                guard let previous = existing as? Object else { throw collision(path) }
                if hooks {
                    guard !previous.isEmpty, previous.values.allSatisfy(ownsHooks) else { throw collision(path) }
                } else {
                    guard let args = previous["args"] as? [String], args.contains(where: usesHelper) else { throw collision(path) }
                    var oldTools = previous["tools"] as? Object ?? [:]
                    for (name, spec) in tools where oldTools[name] == nil { oldTools[name] = spec }
                    merged["tools"] = oldTools
                }
                // Foundation's NSDictionary comparisons bridge nested JSON
                // numbers and booleans differently on macOS and Linux.
                func normalized(_ object: Any) throws -> Data {
                    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
                }
                if try normalized(previous) == normalized(merged) { continue }
            }
            container["ymux"] = merged
            if hooks { root = container } else { root["mcpServers"] = container }
            let bytes = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            edits.append((path, original, bytes))
        }
        for (path, original, bytes) in edits {
            if let original {
                guard (try? files.destinationOfSymbolicLink(atPath: path.path)) == nil, try Data(contentsOf: path) == original else {
                    throw YmuxError.message("Antigravity's \(path.lastPathComponent) changed or is a symbolic link. Check it before retrying.")
                }
                let backup = path.appendingPathExtension("ymux-backup")
                if !files.fileExists(atPath: backup.path) { try files.copyItem(at: path, to: backup) }
            }
            let stage = directory.appendingPathComponent(".ymux-\(UUID().uuidString)")
            guard files.createFile(atPath: stage.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
                throw YmuxError.message("Can't write Antigravity config in \(directory.path).")
            }
            defer { try? files.removeItem(at: stage) }
            if original == nil { try files.moveItem(at: stage, to: path) }
            else if rename(stage.path, path.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
    private static func collision(_ path: URL) -> YmuxError {
        .message("An existing ymux entry in \(path.path) conflicts with Antigravity integration. Rename that entry or restore your backup before starting a worker.")
    }
}
