import Foundation
import YmuxProtocol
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
        public var patterns: [String]?
        public init(id: String, label: String, pattern: String, patterns: [String]? = nil) {
            self.id = id
            self.label = label
            self.pattern = pattern
            self.patterns = patterns
        }
    }

    /// Generates smart, safe rule suggestions from an ACP `session/request_permission` toolCall payload.
    public static func suggestions(toolName: String, args: Object, existingRules: [AgyApprovalRule] = []) -> (items: [Suggestion], chainedWarning: String?) {
        switch toolName {
        case "run_command":
            let raw = string(args["CommandLine"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return ([], nil) }
            let split = splitChainedCommands(raw)
            if split == nil {
                return (
                    [Suggestion(id: "exact", label: "Exact command", pattern: "command(=\(raw))")],
                    "Commands with shell redirections, substitutions, or subshells cannot be saved as a prefix rule; save the exact command instead."
                )
            }
            if let split, split.count > 1 {
                // Older clients understand only pattern. Their fallback stays the exact line.
                let exact = "command(=\(raw))"
                var items = [Suggestion(id: "exact", label: "Exact command", pattern: exact)]
                var seen = Set<String>(), missing: [String] = []
                for segment in split {
                    let args: Object = ["CommandLine": segment]
                    guard !matchesAny(existingRules, toolName: toolName, args: args) else { continue }
                    let prefix = leadingNonFlagWords(shellWords(segment), maxCount: 3).joined(separator: " ")
                    // Quoting or whitespace normalization can change a prefix. Never suggest
                    // a wildcard, regex, or a prefix that doesn't even match the segment.
                    let candidate = "command(\(prefix))"
                    let safe = !prefix.isEmpty && prefix != "*" && !prefix.hasSuffix(" *")
                        && !prefix.hasPrefix("=") && !prefix.hasPrefix("regex:")
                        && AgyApprovalRule(pattern: candidate).matchesDirect(toolName: toolName, args: args)
                    let pattern = safe ? candidate : "command(=\(segment))"
                    if seen.insert(pattern).inserted { missing.append(pattern) }
                }
                if !missing.isEmpty {
                    let label = missing.count == 1 ? "Allow missing segment" : "Allow \(missing.count) missing segments"
                    items.insert(Suggestion(id: "missing_segments", label: label, pattern: exact, patterns: missing), at: 0)
                }
                return (items, "Each segment rule also allows that command on its own. Choose Exact command to allow only this full line.")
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

    /// Evaluates whether any rule (or combination of rules for safely chained shell commands)
    /// allows an ACP tool call.
    public static func matchesAny(_ rules: [AgyApprovalRule], toolName: String, args: Object) -> Bool {
        guard !rules.isEmpty else { return false }
        if rules.contains(where: { $0.matchesDirect(toolName: toolName, args: args) }) {
            return true
        }
        guard toolName == "run_command" else { return false }
        let cmd = string(args["CommandLine"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, let segments = splitChainedCommands(cmd), segments.count >= 2 else {
            return false
        }
        return segments.allSatisfy { segment in
            let segArgs: Object = ["CommandLine": segment]
            return rules.contains(where: { $0.matchesDirect(toolName: "run_command", args: segArgs) })
        }
    }

    /// Evaluates whether any explicit deny rule matches an ACP tool call.
    /// Unlike allow matching (every segment must match), a deny rule blocks auto-approval
    /// if the full tool call OR any sub-command segment matches.
    public static func matchesAnyDeny(_ rules: [AgyApprovalRule], toolName: String, args: Object) -> Bool {
        guard !rules.isEmpty else { return false }
        if rules.contains(where: { $0.matchesDirect(toolName: toolName, args: args) }) {
            return true
        }
        guard toolName == "run_command" else { return false }
        let cmd = string(args["CommandLine"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return false }
        let candidates = splitChainedCommands(cmd) ?? extractDenyCandidateSegments(cmd)
        return candidates.contains { segment in
            rules.contains(where: { $0.matchesDenyCommandSegment(segment) })
        }
    }

    /// Evaluates whether this rule allows an ACP tool call.
    public func matches(toolName: String, args: Object) -> Bool {
        Self.matchesAny([self], toolName: toolName, args: args)
    }

    private func matchesDirect(toolName: String, args: Object) -> Bool {
        guard let (action, target) = AgyRuleSyntax.parse(pattern) else { return false }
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
            // Word-boundary prefix match; only match a single lexically safe command segment.
            guard let segments = Self.splitChainedCommands(cmd), segments.count == 1 else { return false }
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
            guard !parts.isEmpty else { return false }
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

    private func matchesDenyCommandSegment(_ segment: String) -> Bool {
        guard let (action, target) = AgyRuleSyntax.parse(pattern), action == "command" else { return false }
        let cmd = segment.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let cleanTarget = target.hasSuffix(" *") ? String(target.dropLast(2)) : target
        guard !cleanTarget.isEmpty else { return false }
        if cmd == cleanTarget { return true }
        return cmd.hasPrefix(cleanTarget + " ") || cmd.hasPrefix(cleanTarget + "\t")
    }

    /// Converts this rule into Antigravity CLI's `settings.json` `permissions.allow` syntax.
    public var agySettingsRule: String? {
        guard let (action, target) = AgyRuleSyntax.parse(pattern) else { return nil }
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

    public static func isValid(_ pattern: String) -> Bool { AgyRuleSyntax.isValid(pattern) }

    private static func pathMatches(_ path: String, pattern: String) -> Bool {
        if pattern == "*" { return true }
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        if pattern.hasSuffix("/*") {
            let dir = URL(fileURLWithPath: String(pattern.dropLast(2))).standardizedFileURL.path
            return canonical == dir || canonical.hasPrefix(dir + "/")
        }
        return canonical == URL(fileURLWithPath: pattern).standardizedFileURL.path
    }

    /// Safely splits a shell command line on unquoted top-level control operators (`&&`, `||`, `;`, `|`).
    /// Returns `nil` for any unsafe or ambiguous shell construct that cannot be safely approved segment-by-segment:
    /// - command substitution `$(...)` or backticks (unquoted or inside double quotes)
    /// - process substitution `<(...)` / `>(...)`
    /// - unquoted newlines `\n` / `\r`
    /// - standalone background operator `&` (distinct from `&&` and fd-duplication `2>&1` / `1>&2`)
    /// - unquoted subshells / command groups `(`, `)`, `{`, `}`
    /// - unclosed quotes or dangling escapes
    /// - empty segments (leading/trailing/consecutive operators)
    /// - unquoted file-write redirections (`>`, `>>`, `2>file`, `&>`, etc.), while permitting `2>&1` and `1>&2`
    public static func splitChainedCommands(_ command: String) -> [String]? {
        let chars = Array(command)
        var segments: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var i = 0

        func flushSegment() -> Bool {
            let trimmed = current.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return false }
            segments.append(trimmed)
            current = ""
            return true
        }

        while i < chars.count {
            let c = chars[i]
            if escaped {
                current.append(c)
                escaped = false
                i += 1
                continue
            }
            if inSingle {
                current.append(c)
                if c == "'" { inSingle = false }
                i += 1
                continue
            }
            if inDouble {
                if c == "\\" {
                    escaped = true
                    current.append(c)
                    i += 1
                    continue
                }
                if c == "\"" {
                    inDouble = false
                    current.append(c)
                    i += 1
                    continue
                }
                if c == "`" { return nil }
                if c == "$" && i + 1 < chars.count && chars[i + 1] == "(" { return nil }
                current.append(c)
                i += 1
                continue
            }

            // Unquoted top-level state.
            if c == "\\" {
                escaped = true
                current.append(c)
                i += 1
                continue
            }
            if c == "'" {
                inSingle = true
                current.append(c)
                i += 1
                continue
            }
            if c == "\"" {
                inDouble = true
                current.append(c)
                i += 1
                continue
            }
            if c == "\n" || c == "\r" || c == "`" { return nil }
            if c == "(" || c == ")" || c == "{" || c == "}" { return nil }
            if c == "$" && i + 1 < chars.count && chars[i + 1] == "(" { return nil }
            if (c == "<" || c == ">") && i + 1 < chars.count && chars[i + 1] == "(" { return nil }

            if c == ">" {
                // Allow only standalone fd-merge redirections `2>&1` and `1>&2`.
                if i + 2 < chars.count,
                   chars[i + 1] == "&",
                   let prevDigit = current.last,
                   (prevDigit == "2" && chars[i + 2] == "1") || (prevDigit == "1" && chars[i + 2] == "2") {
                    let beforePrev = current.dropLast().last
                    let boundaryBefore = beforePrev == nil || beforePrev == " " || beforePrev == "\t"
                    let afterNext: Character? = (i + 3 < chars.count) ? chars[i + 3] : nil
                    let boundaryAfter = afterNext == nil || afterNext == " " || afterNext == "\t"
                        || afterNext == ";" || afterNext == "|" || afterNext == "&"
                    if boundaryBefore && boundaryAfter {
                        current.append(c)
                        current.append(chars[i + 1])
                        current.append(chars[i + 2])
                        i += 3
                        continue
                    }
                }
                return nil
            }

            if c == "&" {
                if i + 1 < chars.count && chars[i + 1] == "&" {
                    guard flushSegment() else { return nil }
                    i += 2
                    continue
                }
                return nil
            }

            if c == "|" {
                guard flushSegment() else { return nil }
                if i + 1 < chars.count && chars[i + 1] == "|" {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }

            if c == ";" {
                guard flushSegment() else { return nil }
                i += 1
                continue
            }

            current.append(c)
            i += 1
        }

        if escaped || inSingle || inDouble { return nil }
        guard flushSegment() else { return nil }
        return segments
    }

    /// Best-effort segment extractor used exclusively for `permissions.deny` matching when a
    /// compound command contains syntax rejected by `splitChainedCommands` (redirections, newlines,
    /// command substitutions, subshells, etc.), so deny rules cannot be bypassed by wrapping.
    private static func extractDenyCandidateSegments(_ command: String) -> [String] {
        let chars = Array(command)
        var out: [String] = []
        var cur = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var i = 0

        func emit() {
            let trimmed = cur.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
            cur = ""
        }

        while i < chars.count {
            let c = chars[i]
            if escaped { cur.append(c); escaped = false; i += 1; continue }
            if inSingle {
                cur.append(c)
                if c == "'" { inSingle = false }
                i += 1
                continue
            }
            if inDouble {
                if c == "\\" { escaped = true; cur.append(c); i += 1; continue }
                if c == "\"" { inDouble = false; cur.append(c); i += 1; continue }
                if c == "`" { emit(); i += 1; continue }
                if c == "$" && i + 1 < chars.count && chars[i + 1] == "(" { emit(); i += 2; continue }
                if c == ")" { emit(); i += 1; continue }
                cur.append(c)
                i += 1
                continue
            }
            if c == "\\" { escaped = true; cur.append(c); i += 1; continue }
            if c == "'" { inSingle = true; cur.append(c); i += 1; continue }
            if c == "\"" { inDouble = true; cur.append(c); i += 1; continue }
            if c == "$" && i + 1 < chars.count && chars[i + 1] == "(" { emit(); i += 2; continue }
            if c == "\n" || c == "\r" || c == ";" || c == "|" || c == "&" || c == "`"
                || c == "(" || c == ")" || c == "{" || c == "}" || c == ">" || c == "<" {
                emit()
                i += 1
                continue
            }
            cur.append(c)
            i += 1
        }
        emit()
        return out
    }

    /// Detects shell chaining or unsafe shell constructs that cannot be saved as a single prefix rule.
    static func hasShellChaining(_ command: String) -> Bool {
        guard let segments = splitChainedCommands(command) else { return true }
        return segments.count > 1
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
            // Stop before redirections, paths, URLs, or version literals (e.g. v0.369.0).
            if !out.isEmpty && (token.contains(">") || token.contains("<") || token.contains("/") || token.contains("://") || token.range(of: #"^v?\d+\.\d+"#, options: .regularExpression) != nil) {
                break
            }
            out.append(token)
            if out.count >= maxCount { break }
        }
        return out
    }
}

struct AgyAllowRulesCache {
    private var cache = AgySettingsRulesCache()
    mutating func rules(at url: URL) -> [AgyApprovalRule] {
        cache.rules(at: url, read: AgySettingsSync.readAllowRules)
    }
}

struct AgyDenyRulesCache {
    private var cache = AgySettingsRulesCache()
    mutating func rules(at url: URL) -> [AgyApprovalRule] {
        cache.rules(at: url, read: AgySettingsSync.readDenyRules)
    }
}

/// Avoids blocking disk JSON reads on every permission request and degrades safely to `[]`
/// if the file is missing, unreadable, or malformed.
private struct AgySettingsRulesCache {
    private var cachedPath: String?
    private var cachedMtimeSec: Int = 0
    private var cachedMtimeNsec: Int = 0
    private var cachedSize: Int64 = -1
    private var cachedInode: UInt64 = 0
    private var cachedRules: [AgyApprovalRule] = []

    mutating func rules(at url: URL, read: (URL) -> [AgyApprovalRule]) -> [AgyApprovalRule] {
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= AgySettingsSync.byteLimit, access(path, R_OK) == 0 else {
            cachedPath = path
            cachedSize = -1
            cachedRules = []
            return []
        }
        #if os(macOS)
        let mSec = Int(info.st_mtimespec.tv_sec)
        let mNsec = Int(info.st_mtimespec.tv_nsec)
        #else
        let mSec = Int(info.st_mtim.tv_sec)
        let mNsec = Int(info.st_mtim.tv_nsec)
        #endif
        let size = Int64(info.st_size)
        let inode = UInt64(info.st_ino)
        if cachedPath == path && cachedMtimeSec == mSec && cachedMtimeNsec == mNsec
            && cachedSize == size && cachedInode == inode {
            return cachedRules
        }
        let parsed = read(url)
        cachedPath = path
        cachedMtimeSec = mSec
        cachedMtimeNsec = mNsec
        cachedSize = size
        cachedInode = inode
        cachedRules = parsed
        return parsed
    }
}

/// Safely reads and updates `~/.gemini/antigravity-cli/settings.json` (`permissions.allow` / `permissions.deny`)
/// without dropping unknown keys or clobbering symlinks.
enum AgySettingsSync {
    static let byteLimit = 2 * 1024 * 1024
    static var defaultSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    }

    static func readAllowRules(from path: URL = defaultSettingsURL) -> [AgyApprovalRule] {
        readRules("allow", from: path)
    }

    static func readDenyRules(from path: URL = defaultSettingsURL) -> [AgyApprovalRule] {
        readRules("deny", from: path)
    }

    private static func readRules(_ key: String, from path: URL) -> [AgyApprovalRule] {
        // A path can be replaced after the cache's stat. Check the opened file too,
        // and cap the read even when a writer grows it underneath us.
        let fd = open(path.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= byteLimit,
              let data = try? file.read(upToCount: byteLimit + 1), data.count == info.st_size,
              let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let permissions = root["permissions"] as? Object,
              let rules = permissions[key] as? [String] else {
            return []
        }
        return rules.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard AgyApprovalRule.isValid(trimmed) else { return nil }
            return AgyApprovalRule(pattern: trimmed, syncedToSettings: true)
        }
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
