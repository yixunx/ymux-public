import Foundation

/// Folder trust for agents a server starts (the owner's decision A, docs/ymuxd.md).
///
/// Claude Code and Codex each stop at a "do you trust this folder?" prompt the first
/// time they run in a folder, and on a server nobody is at the terminal to answer. So
/// `ymuxd`, and only `ymuxd`, marks a folder trusted right before it starts an agent
/// there, and only a folder ymux created (under its projects folder) or registered (a
/// project's code workspace). The Mac app never does this.
public enum FolderTrust {
    /// Claude Code's `~/.claude.json`: `projects[folder].hasTrustDialogAccepted = true`,
    /// keeping everything else in the file. No write when it's already set.
    public static func trustForClaude(_ folder: String, home: URL) throws {
        let file = home.appendingPathComponent(".claude.json")
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: file) {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw YmuxError.message("\(file.path) isn't a JSON object; folder trust not written")
            }
            root = object
        }
        var projects = root["projects"] as? [String: Any] ?? [:]
        var entry = projects[folder] as? [String: Any] ?? [:]
        if entry["hasTrustDialogAccepted"] as? Bool == true { return }
        entry["hasTrustDialogAccepted"] = true
        projects[folder] = entry; root["projects"] = projects
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try write(data, to: file)
    }

    /// Codex's `config.toml` (in `CODEX_HOME`, else `~/.codex`): a `[projects."<folder>"]`
    /// table with `trust_level = "trusted"`, editing only that table's line.
    public static func trustForCodex(_ folder: String, home: URL, codexHome: String? = ProcessInfo.processInfo.environment["CODEX_HOME"]) throws {
        let directory = codexHome.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
        let file = directory.appendingPathComponent("config.toml")
        var lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        let header = "[projects." + tomlString(folder) + "]"
        let trusted = "trust_level = \"trusted\""
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header }) {
            let end = lines[(start + 1)...].firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.count
            if let line = lines[(start + 1)..<end].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("trust_level") }) {
                if lines[line].trimmingCharacters(in: .whitespaces) == trusted { return }
                lines[line] = trusted
            } else {
                lines.insert(trusted, at: start + 1)
            }
        } else {
            while let last = lines.last, last.isEmpty { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines += [header, trusted]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try write(Data((lines.joined(separator: "\n") + "\n").utf8), to: file)
    }

    /// A TOML basic string.
    static func tomlString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    /// Whether `folder` is inside `root` (both resolved), so ymux created or registered it.
    public static func isManaged(_ folder: String, root: String) -> Bool {
        guard !root.isEmpty, !folder.isEmpty else { return false }
        let base = canonical(root), path = canonical(folder)
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }
    /// The folder as the agent's own `getcwd` reports it, which is how both CLIs key their
    /// trust: links resolved (`realpath`; Foundation's resolving drops macOS's /private).
    public static func canonical(_ folder: String) -> String {
        let expanded = (folder as NSString).expandingTildeInPath
        guard let resolved = realpath(expanded, nil) else { return URL(fileURLWithPath: expanded).standardizedFileURL.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    /// Replaces the file atomically, owner-only, as both CLIs keep theirs.
    private static func write(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

@MainActor extension Coordinator {
    /// Marks the session's folder trusted for its provider, when this host does that
    /// (`trustsManagedFolders`, set by ymuxd) and ymux manages the folder. Errors are
    /// noted, not thrown: an untrusted folder shows as the agent's start problem.
    func trustManagedFolder(_ session: Session) {
        guard trustsManagedFolders else { return }
        // Created: under the projects folder. Registered: a code workspace bound to a project.
        let roots = [state.settings.projectRoot] + state.workspaceBindings.values.flatMap { $0 }
        guard roots.contains(where: { FolderTrust.isManaged(session.workspace, root: $0) }) else { return }
        let folder = FolderTrust.canonical(session.workspace)
        do {
            switch session.provider {
            case .agy: break // Trust is scoped to the TUI process through --settings.
            case .pi: break // pi owns permission extensions and trust; ymux adds no policy.
            case .claude: try FolderTrust.trustForClaude(folder, home: trustHome)
            case .codex: try FolderTrust.trustForCodex(folder, home: trustHome)
            }
        } catch { errorMessage = "Folder trust for \(folder): \(error.localizedDescription)" }
    }
}
