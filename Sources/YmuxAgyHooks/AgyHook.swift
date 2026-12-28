import Foundation

/// The hook sees agy's raw arguments. Only a tool identifier, a short
/// description and a step number may leave the process for a tool event.
package enum AgyHook {
    typealias JSON = [String: Any]

    package static func toolFields(_ payload: [String: Any]) -> [String: Any] {
        guard let call = payload["toolCall"] as? JSON, let name = call["name"] as? String,
              name.utf8.count <= 100, name.range(of: #"^[A-Za-z_][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil else { return [:] }
        var fields: JSON = ["tool": name]
        fields["stepIdx"] = payload["stepIdx"] as? Int
        guard payload["hookEventName"] as? String == "PreToolUse", let args = call["args"] as? JSON else { return fields }
        if name == "run_command" {
            let command = commandPrefix(args["CommandLine"] as? String ?? "")
            let outside = args["BypassSandbox"] as? Bool == true ? " (outside sandbox)" : ""
            fields["preview"] = (command.map { "Run " + $0 } ?? "Run command") + outside
        } else if let action = fileActions[name], let path = (args["Path"] ?? args["TargetFile"] ?? args["AbsolutePath"]) as? String {
            let roots = payload["workspacePaths"] as? [String] ?? []
            let outside = path.hasPrefix("/") && !roots.isEmpty && !roots.contains { root in
                let directory = (root as NSString).standardizingPath
                let target = (path as NSString).standardizingPath
                return target == directory || target.hasPrefix(directory == "/" ? "/" : directory + "/")
            }
            fields["preview"] = action + (fileLabel(path).map { " " + $0 } ?? "") + (outside ? " (outside workspace)" : "")
        }
        return fields
    }

    static let fileActions = ["write_file": "Write file", "write_to_file": "Write file", "create_file": "Create file",
                              "read_file": "Read file", "view_file": "View file", "edit_file": "Edit file",
                              "replace_file_content": "Edit file", "multi_replace_file_content": "Edit file", "delete_file": "Delete file"]

    // Never echo a command line, environment assignments, scripts, URLs or
    // toolSummary. Only return literals from this allowlist.
    private static func commandPrefix(_ line: String) -> String? {
        let words = line.prefix(200).split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return nil }
        let program = (first as NSString).lastPathComponent
        let prefixes = ["python3 -m unittest", "python -m unittest", "python3 -m pytest", "python -m pytest",
                        "git status", "git diff", "git log", "git show", "git add", "git commit", "git push",
                        "swift test", "swift build", "npm test", "npm run", "cargo test", "go test",
                        "python3", "python", "git", "swift", "npm", "cargo", "go", "node", "pytest", "uv",
                        "bash", "sh", "zsh", "ls", "mkdir", "find", "cat", "grep", "rg", "cp", "mv", "rm",
                        "curl", "make", "touch", "sed", "echo", "xcodebuild"]
        let command = [program] + words.dropFirst()
        return prefixes.first { command.starts(with: $0.components(separatedBy: " ")) }
    }

    private static func fileLabel(_ path: String) -> String? {
        guard !path.contains("://"), !path.contains("@"), !path.contains("?"), !path.contains("#") else { return nil }
        if path.hasSuffix("/.git/info/exclude") { return "…/.git/info/exclude" }
        let name = (path as NSString).lastPathComponent
        guard name.utf8.count <= 56,
              name.range(of: #"^[\p{L}0-9_][\p{L}0-9_. -]*\z"#, options: .regularExpression) != nil,
              name.range(of: #"(?i)token|secret|passwd|password|credential|api[-_ ]?key|private|id_rsa|id_ed25519|\.(pem|key|p12|pfx)|^(sk[-_]|gh[pousr]_|github_pat_|AKIA|xox[baprs]-)|[a-z0-9_-]{25}"#, options: .regularExpression) == nil else { return nil }
        return "…/" + name
    }

    /// CLI 1.6.4 supplies transcript_full.jsonl as transcriptPath. The
    /// transcript.jsonl beside it replaces the middle of long answers.
    package static func lastAnswer(_ payload: [String: Any], allowAbbreviated: Bool = false) -> String? {
        guard let id = payload["conversationId"] as? String, UUID(uuidString: id) != nil else { return nil }
        let suffix = "/" + id + "/.system_generated/logs"
        let paths = [(payload["transcriptPath"] as? String).map { ($0 as NSString).deletingLastPathComponent },
                     (payload["artifactDirectoryPath"] as? String).map { $0 + "/.system_generated/logs" }]
        guard let logs = paths.compactMap({ $0 }).first(where: { $0.hasSuffix(suffix) }) else { return nil }
        let full = logs + "/transcript_full.jsonl"
        let complete = FileManager.default.fileExists(atPath: full)
        guard let file = FileHandle(forReadingAtPath: complete ? full : logs + "/transcript.jsonl") else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        try? file.seek(toOffset: size - min(1_048_576, size))
        guard let bytes = try? file.read(upToCount: 1_048_576), let line = bytes.split(separator: 10).last,
              let row = try? JSONSerialization.jsonObject(with: line) as? JSON,
              row["type"] as? String == "PLANNER_RESPONSE", row["status"] as? String == "DONE",
              let text = row["content"] as? String else { return nil }
        if !complete, !allowAbbreviated, text.range(of: #"<truncated \d+ bytes>"#, options: .regularExpression) != nil { return nil }
        return String(text.prefix(200_000))
    }
}
