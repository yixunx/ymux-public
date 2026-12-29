import Foundation
#if os(macOS)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// One persistent or session-scoped auto-approval rule for Antigravity ACP tool calls.
/// Canonical pattern syntax aligns with Antigravity CLI's `permissions.allow`:
/// - `command(git status)`         — word-boundary prefix on non-chained commands
/// - `command(=exact command)`     — exact command match (synced to settings.json as `command(regex:^...$)`)
/// - `command(regex:^...$)`        — regular expression over the command line
/// - `mcp(server/tool)` or `mcp(server/*)`
/// - `write_file(/dir/*)`, `edit_file(/dir/*)`, `read_file(/dir/*)`
public struct AgyApprovalRule: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var pattern: String
    public var syncedToSettings: Bool
    public var createdAt: Date

    public init(id: String = UUID().uuidString, pattern: String, syncedToSettings: Bool = false, createdAt: Date = Date()) {
        self.id = id
        self.pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        self.syncedToSettings = syncedToSettings
        self.createdAt = createdAt
    }

    public struct Suggestion: Codable, Equatable, Hashable, Sendable {
        public var id: String
        public var label: String
        public var pattern: String
        public init(id: String, label: String, pattern: String) {
            self.id = id
            self.label = label
            self.pattern = pattern
        }
    }

    /// Generates smart, safe rule suggestions from an ACP `session/request_permission` toolCall payload.
    public static func suggestions(toolName: String, args: Object) -> (items: [Suggestion], chainedWarning: String?) {
        switch toolName {
        case "run_command":
            let raw = string(args["CommandLine"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return ([], nil) }
            if hasShellChaining(raw) {
                return (
                    [Suggestion(id: "exact", label: "Exact command", pattern: "command(=\(raw))")],
                    "Chained commands (&&, ||, ;, |) cannot be saved as a prefix rule."
                )
            }
            let tokens = shellWords(raw)
            var out: [Suggestion] = []
            var seen = Set<String>()
            func add(_ id: String, _ label: String, _ pat: String) {
                if seen.insert(pat).inserted { out.append(Suggestion(id: id, label: label, pattern: pat)) }
            }
            // Prefer subcommand prefix (up to 3 non-flag words) if distinct from exact command.
            let leading = leadingNonFlagWords(tokens, maxCount: 3)
            if leading.count >= 3 {
                add("subcmd", "Subcommand prefix", "command(\(leading.joined(separator: " ")))")
                add("group", "Command group", "command(\(leading.prefix(2).joined(separator: " ")))")
            } else if leading.count == 2 {
                add("subcmd", "Subcommand prefix", "command(\(leading.joined(separator: " ")))")
                add("group", "Base command", "command(\(leading[0]))")
            } else if leading.count == 1, tokens.count > 1 {
                add("subcmd", "Command prefix", "command(\(leading[0]))")
            }
            add("exact", "Exact command", "command(=\(raw))")
            return (out, nil)

        case "call_mcp_tool":
            let server = string(args["ServerName"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tool = string(args["ToolName"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !server.isEmpty else { return ([], nil) }
            var out: [Suggestion] = []
            if !tool.isEmpty {
                out.append(Suggestion(id: "tool", label: "This MCP tool", pattern: "mcp(\(server)/\(tool))"))
            }
            out.append(Suggestion(id: "server", label: "All tools on \(server)", pattern: "mcp(\(server)/*)"))
            return (out, nil)

        case "write_file", "edit_file", "read_file":
            let path = [string(args["Path"]), string(args["TargetFile"]), string(args["AbsolutePath"])]
                .first { !$0.isEmpty } ?? ""
            guard !path.isEmpty else { return ([], nil) }
            let url = URL(fileURLWithPath: path)
            let dir = url.deletingLastPathComponent().path
            var out: [Suggestion] = []
            if !dir.isEmpty && dir != "/" {
                out.append(Suggestion(id: "folder", label: "Files in folder", pattern: "\(toolName)(\(dir)/*)"))
            }
            out.append(Suggestion(id: "file", label: "Exact file", pattern: "\(toolName)(\(path))"))
            return (out, nil)

        default:
            guard !toolName.isEmpty else { return ([], nil) }
            return ([Suggestion(id: "tool", label: "Allow \(toolName)", pattern: "\(toolName)(*)")], nil)
        }
    }

    /// Evaluates whether this rule allows an ACP tool call.
    public func matches(toolName: String, args: Object) -> Bool {
        guard let (action, target) = Self.parse(pattern) else { return false }
        switch action {
        case "command":
            guard toolName == "run_command" else { return false }
            let cmd = string(args["CommandLine"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return false }
            if target == "*" { return true }
            if target.hasPrefix("=") {
                return cmd == String(target.dropFirst())
            }
            if target.hasPrefix("regex:") {
                let expr = String(target.dropFirst("regex:".count))
                guard let re = try? NSRegularExpression(pattern: expr) else { return false }
                let range = NSRange(cmd.startIndex..<cmd.endIndex, in: cmd)
                return re.firstMatch(in: cmd, range: range) != nil
            }
            // Word-boundary prefix match; never match chained commands via a prefix rule.
            guard !Self.hasShellChaining(cmd) else { return false }
            let cleanTarget = target.hasSuffix(" *") ? String(target.dropLast(2)) : target
            guard !cleanTarget.isEmpty else { return false }
            if cmd == cleanTarget { return true }
            return cmd.hasPrefix(cleanTarget + " ") || cmd.hasPrefix(cleanTarget + "\t")

        case "mcp":
            guard toolName == "call_mcp_tool" else { return false }
            let server = string(args["ServerName"])
            let tool = string(args["ToolName"])
            guard !server.isEmpty else { return false }
            if target == "*" { return true }
            let sep: Character = target.contains("/") ? "/" : ":"
            let parts = target.split(separator: sep, maxSplits: 1).map(String.init)
            if parts.count == 1 { return server == parts[0] }
            guard server == parts[0] else { return false }
            return parts[1] == "*" || tool == parts[1]

        case "write_file", "edit_file", "read_file":
            guard toolName == action else { return false }
            let path = [string(args["Path"]), string(args["TargetFile"]), string(args["AbsolutePath"])]
                .first { !$0.isEmpty } ?? ""
            guard !path.isEmpty else { return false }
            return Self.pathMatches(path, pattern: target)

        default:
            return toolName == action && (target == "*" || target.isEmpty)
        }
    }

    /// Converts this rule into Antigravity CLI's `settings.json` `permissions.allow` syntax.
    public var agySettingsRule: String? {
        guard let (action, target) = Self.parse(pattern) else { return nil }
        switch action {
        case "command":
            if target.hasPrefix("=") {
                let exact = String(target.dropFirst())
                return "command(regex:^\(NSRegularExpression.escapedPattern(for: exact))$)"
            }
            if target.hasSuffix(" *") {
                return "command(\(target.dropLast(2)))"
            }
            return "command(\(target))"
        case "mcp":
            let normalized = target.replacingOccurrences(of: ":", with: "/")
            return "mcp(\(normalized))"
        case "write_file", "edit_file", "read_file":
            return "\(action)(\(target))"
        default:
            return nil
        }
    }

    public static func isValid(_ pattern: String) -> Bool { parse(pattern) != nil }

    static func parse(_ raw: String) -> (action: String, target: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.firstIndex(of: "("), trimmed.hasSuffix(")") else { return nil }
        let action = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
        let target = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        guard !action.isEmpty, !target.isEmpty else { return nil }
        return (action, target)
    }

    private static func pathMatches(_ path: String, pattern: String) -> Bool {
        if pattern == "*" { return true }
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        if pattern.hasSuffix("/*") {
            let dir = URL(fileURLWithPath: String(pattern.dropLast(2))).standardizedFileURL.path
            return canonical == dir || canonical.hasPrefix(dir + "/")
        }
        return canonical == URL(fileURLWithPath: pattern).standardizedFileURL.path
    }

    /// Detects unquoted shell control operators that could smuggle a second command past a prefix rule.
    static func hasShellChaining(_ command: String) -> Bool {
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if escaped { escaped = false; i += 1; continue }
            if c == "\\" && !inSingle { escaped = true; i += 1; continue }
            if c == "'" && !inDouble { inSingle.toggle(); i += 1; continue }
            if c == "\"" && !inSingle { inDouble.toggle(); i += 1; continue }
            if !inSingle && !inDouble {
                if c == "\n" || c == "\r" || c == ";" || c == "|" || c == "&" || c == "`" { return true }
                if c == "$" && i + 1 < chars.count && chars[i + 1] == "(" { return true }
            } else if inDouble {
                if c == "`" { return true }
                if c == "$" && i + 1 < chars.count && chars[i + 1] == "(" { return true }
            }
            i += 1
        }
        return false
    }

    private static func shellWords(_ command: String) -> [String] {
        var words: [String] = []
        var cur = ""
        var inSingle = false, inDouble = false, escaped = false
        for c in command {
            if escaped { cur.append(c); escaped = false; continue }
            if c == "\\" && !inSingle { escaped = true; continue }
            if c == "'" && !inDouble { inSingle.toggle(); continue }
            if c == "\"" && !inSingle { inDouble.toggle(); continue }
            if c.isWhitespace && !inSingle && !inDouble {
                if !cur.isEmpty { words.append(cur); cur = "" }
            } else {
                cur.append(c)
            }
        }
        if !cur.isEmpty { words.append(cur) }
        return words
    }

    private static func leadingNonFlagWords(_ tokens: [String], maxCount: Int) -> [String] {
        var out: [String] = []
        for token in tokens {
            if token.hasPrefix("-") { break }
            // Stop before paths, URLs, or version literals (e.g. v0.369.0).
            if !out.isEmpty && (token.contains("/") || token.contains("://") || token.range(of: #"^v?\d+\.\d+"#, options: .regularExpression) != nil) {
                break
            }
            out.append(token)
            if out.count >= maxCount { break }
        }
        return out
    }
}

/// Safely reads and updates `~/.gemini/antigravity-cli/settings.json` (`permissions.allow`)
/// without dropping unknown keys or clobbering symlinks.
enum AgySettingsSync {
    static var defaultSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    }

    @discardableResult
    static func addAllowRule(_ rule: String, to path: URL = defaultSettingsURL) throws -> Bool {
        try updateAllowRules(at: path) { allow in
            guard !allow.contains(rule) else { return false }
            allow.append(rule)
            return true
        }
    }

    @discardableResult
    static func removeAllowRule(_ rule: String, from path: URL = defaultSettingsURL) throws -> Bool {
        try updateAllowRules(at: path) { allow in
            let before = allow.count
            allow.removeAll { $0 == rule }
            return allow.count != before
        }
    }

    private static func updateAllowRules(at path: URL, mutate: (inout [String]) -> Bool) throws -> Bool {
        let files = FileManager.default
        let dir = path.deletingLastPathComponent()
        try files.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(dir.path, O_RDONLY)
        guard fd >= 0 else { throw YmuxError.message("Can't open Antigravity settings directory.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw YmuxError.message("Can't lock Antigravity settings directory.") }
        guard (try? files.destinationOfSymbolicLink(atPath: path.path)) == nil else {
            throw YmuxError.message("Antigravity's settings.json is a symbolic link; not modifying it.")
        }
        var root: Object = [:]
        if files.fileExists(atPath: path.path) {
            let data = try Data(contentsOf: path)
            if !data.allSatisfy({ [9, 10, 13, 32].contains($0) }) {
                guard let parsed = try? JSONSerialization.jsonObject(with: data) as? Object else {
                    throw YmuxError.message("Antigravity's settings.json contains invalid JSON; not modifying it.")
                }
                root = parsed
            }
        }
        var permissions = (root["permissions"] as? Object) ?? [:]
        var allow = (permissions["allow"] as? [String]) ?? []
        guard mutate(&allow) else { return false }
        permissions["allow"] = allow
        root["permissions"] = permissions
        let bytes = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let stage = dir.appendingPathComponent(".ymux-settings-\(UUID().uuidString)")
        guard files.createFile(atPath: stage.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw YmuxError.message("Can't write Antigravity settings.json.")
        }
        defer { try? files.removeItem(at: stage) }
        if !files.fileExists(atPath: path.path) {
            try files.moveItem(at: stage, to: path)
        } else if rename(stage.path, path.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }
}

/// Safe, one-time removal of legacy ymux entries from `~/.gemini/config/{hooks,mcp_config}.json`
/// left behind by the old TUI + 7-channel integration. Touches ONLY entries owned by ymux
/// (`$YMUX_AGY_HELPER`); preserves every user entry and refuses symlinks.
enum AgyLegacyConfigCleanup {
    private static func usesLegacyHelper(_ command: String) -> Bool {
        command.range(of: #"\$(?:YMUX_AGY_HELPER\b|\{YMUX_AGY_HELPER\})"#, options: .regularExpression) != nil
    }

    private static func ownsHooks(_ value: Any) -> Bool {
        guard let hooks = value as? [Object], !hooks.isEmpty else { return false }
        return hooks.allSatisfy { hook in
            if let group = hook["hooks"] { return hook["command"] == nil && ownsHooks(group) }
            guard let command = hook["command"] as? String else { return false }
            return usesLegacyHelper(command)
        }
    }

    /// Returns the filenames from which ymux's legacy entry was removed.
    @discardableResult
    static func removeLegacyEntries(in directory: URL) -> [String] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [] }
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return [] }
        var cleaned: [String] = []
        for filename in ["hooks.json", "mcp_config.json"] {
            let path = directory.appendingPathComponent(filename)
            guard files.fileExists(atPath: path.path),
                  (try? files.destinationOfSymbolicLink(atPath: path.path)) == nil,
                  let data = try? Data(contentsOf: path),
                  var root = (try? JSONSerialization.jsonObject(with: data)) as? Object else { continue }
            let isHooks = filename == "hooks.json"
            var container = isHooks ? root : ((root["mcpServers"] as? Object) ?? [:])
            guard let existing = container["ymux"] as? Object else { continue }
            let owned: Bool
            if isHooks {
                owned = !existing.isEmpty && existing.values.allSatisfy(ownsHooks)
            } else {
                let args = existing["args"] as? [String] ?? []
                owned = args.contains(where: usesLegacyHelper)
            }
            guard owned else { continue }
            container.removeValue(forKey: "ymux")
            if isHooks { root = container } else { root["mcpServers"] = container }
            guard let bytes = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { continue }
            let stage = directory.appendingPathComponent(".ymux-clean-\(UUID().uuidString)")
            guard files.createFile(atPath: stage.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else { continue }
            if rename(stage.path, path.path) == 0 {
                cleaned.append(filename)
            } else {
                try? files.removeItem(at: stage)
            }
        }
        return cleaned
    }
}
