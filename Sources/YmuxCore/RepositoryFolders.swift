import Foundation

extension Coordinator {
    /// ymuxd's file is authoritative, even when a previous run mirrored it in the snapshot.
    public func useRepositoryFoldersFile(_ file: URL, warn: (String) -> Void) {
        repositoryFoldersFile = file
        moveRepositoryFolderOverrides = nil
        state.settings.repositoryFolders = nil
        let folders: [String]
        do {
            folders = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            warn("Ignoring \(file.path): expected a JSON array of repository folders")
            return
        }
        applyRepositoryFoldersFile(folders)
        if moveRepositoryFolderOverrides != folders {
            warn("Goal moves will use defaults. In \(file.path), use absolute paths or paths starting with ~/")
        }
    }

    private func applyRepositoryFoldersFile(_ folders: [String]) {
        // Keep ymuxd's all-or-default behavior for goal moves. Antigravity skips invalid
        // entries individually and never treats a nonempty list as a request for defaults.
        moveRepositoryFolderOverrides = folders.allSatisfy { expandedRepositoryFolder($0) != nil } ? folders : []
        state.settings.repositoryFolders = folders
    }

    private var configuredRepositoryFolders: [String] {
        if repositoryFoldersFile != nil { return state.settings.repositoryFolders ?? [] }
        return moveRepositoryFolderOverrides ?? state.settings.repositoryFolders ?? []
    }

    func repositoryGitRoot(_ environment: [String: String]?) -> String? {
        guard let root = (environment ?? terminalEnvironment)?["GIT_ROOT"] ?? ProcessInfo.processInfo.environment["GIT_ROOT"],
              !root.isEmpty else { return nil }
        return root
    }

    private func expandedRepositoryFolder(_ folder: String) -> String? {
        let path = folder.hasPrefix("~/") ? moveHome.path + folder.dropFirst() : folder
        return path.hasPrefix("/") && !path.contains("\0") ? path : nil
    }

    /// Only explicit roots. Goal moves also search common folders and home by default.
    func agyRepositoryCandidates(gitRoot: String?) -> [String] {
        let folders = configuredRepositoryFolders
        let candidates = folders.isEmpty ? [gitRoot].compactMap { $0 } : folders
        return candidates.compactMap(expandedRepositoryFolder)
    }

    func repositoryFoldersTool(_ name: String, args: Object, environment: [String: String]) throws -> Object {
        let update = name == "ymux_set_repository_folders"
        if update { try saveRepositoryFolders(editedRepositoryFolders(args)) }
        let folders = configuredRepositoryFolders
        let source = folders.isEmpty ? "default" : (moveRepositoryFolderOverrides == nil ? "settings" : "repository-folders.json")
        let gitRoot = repositoryGitRoot(environment)
        var result: Object = ["folders": folders, "source": source, "git_root": gitRoot as Any? ?? NSNull(),
                              "effective_agy_folders": Self.agyAdditionalFolders(agyRepositoryCandidates(gitRoot: gitRoot))]
        if update { result["message"] = "Changes apply to new or resumed Antigravity sessions." }
        return result
    }

    private func editedRepositoryFolders(_ args: Object) throws -> [String] {
        let replace = args["folders"] != nil
        let incremental = args["add"] != nil || args["remove"] != nil
        guard replace != incremental else {
            throw YmuxError.message("Pass folders alone to replace the list, or add and/or remove to edit it.")
        }
        func paths(_ key: String) throws -> [String] {
            guard let value = args[key] else { return [] }
            guard let folders = value as? [String] else { throw YmuxError.message("\(key) must be an array of folder paths.") }
            return try folders.map { folder in
                guard let expanded = expandedRepositoryFolder(folder) else {
                    throw YmuxError.message("Use absolute paths or paths beginning with ~/ without NUL characters in \(key).")
                }
                let path = FolderTrust.canonical(expanded)
                guard path != "/" else { throw YmuxError.message("The filesystem root / cannot be a repository folder.") }
                if key != "remove" {
                    var directory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: expanded, isDirectory: &directory), directory.boolValue else {
                        throw YmuxError.message("Expected an existing directory for \(key): \(folder)")
                    }
                }
                return path
            }
        }
        let additions = try paths(replace ? "folders" : "add")
        let removals = Set(try paths("remove"))
        guard replace || !additions.isEmpty || !removals.isEmpty else {
            throw YmuxError.message("Supply a path to add or remove. Use folders: [] to clear the list.")
        }
        guard removals.isDisjoint(with: additions) else {
            throw YmuxError.message("The same folder cannot appear in both add and remove.")
        }
        var seen = Set<String>()
        let existing = replace ? [] : configuredRepositoryFolders
        return (existing + additions).filter { folder in
            // Preserve settings entries (including offline mounts) unless explicitly removed.
            let key = expandedRepositoryFolder(folder).map(FolderTrust.canonical) ?? folder
            return !removals.contains(key) && seen.insert(key).inserted
        }
    }

    private func saveRepositoryFolders(_ folders: [String]) throws {
        if let file = repositoryFoldersFile {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(folders).write(to: file, options: .atomic)
            applyRepositoryFoldersFile(folders)
        } else {
            let previous = state.settings.repositoryFolders
            state.settings.repositoryFolders = folders
            do { try persist("settings.repository_folders") }
            catch { state.settings.repositoryFolders = previous; throw error }
            if moveRepositoryFolderOverrides != nil { moveRepositoryFolderOverrides = folders }
        }
    }
}
