import Foundation

/// The vault plugin that switches workspaces: Project Workspaces, or its former xmux-era name.
public enum ObsidianWorkspacePlugin: String, CaseIterable, Sendable {
    case projectWorkspaces = "project-workspaces"
    case legacyXmux = "xmux-workspaces"

    var urlAction: String { self == .projectWorkspaces ? "project-workspaces" : "xmux-open" }
}

/// The notes project determines the workspace, even when the agent runs in a code checkout.
public struct ObsidianProjectTarget: Equatable {
    public let vault: String
    public let project: String
    public let file: String
    public let plugin: ObsidianWorkspacePlugin?
    public var usesWorkspaces: Bool { plugin != nil }

    /// A remote host's project's workspace: that of its synced copy in one of `vaults`,
    /// or nil while this Mac has no copy, as for a local project outside any vault (#292).
    public static func resolve(remoteProjectPath: String, vaults: LocalObsidianVaults) -> Self? {
        guard case .found(let local) = vaults.project(remotePath: remoteProjectPath) else { return nil }
        return resolve(projectPath: local)
    }

    public static func resolve(projectPath: String) -> Self? {
        let project = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().standardizedFileURL
        guard let vault = vault(containing: project.deletingLastPathComponent()) else { return nil }
        let relative = project.pathComponents.dropFirst(vault.pathComponents.count).joined(separator: "/")
        let plugin = ObsidianWorkspacePlugin.allCases.first {
            FileManager.default.fileExists(atPath: vault.appendingPathComponent(".obsidian/plugins/\($0.rawValue)/main.js").path)
        }
        return Self(vault: vault.lastPathComponent, project: project.lastPathComponent, file: relative + "/PROJECT.md", plugin: plugin)
    }
    /// The vault (the folder with `.obsidian`) that is `folder` or holds it.
    static func vault(containing folder: URL) -> URL? {
        var ancestor = folder
        while ancestor.path != "/" {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".obsidian").path, isDirectory: &directory), directory.boolValue { return ancestor }
            ancestor.deleteLastPathComponent()
        }
        return nil
    }
    public var url: URL {
        var value = URLComponents(); value.scheme = "obsidian"; value.host = plugin?.urlAction ?? "open"
        value.queryItems = [URLQueryItem(name: "vault", value: vault), URLQueryItem(name: "file", value: file)]
        if usesWorkspaces { value.queryItems?.append(URLQueryItem(name: "project", value: project)) }
        return value.url!
    }
    public var cliArguments: [String]? {
        guard let plugin, let data = try? JSONSerialization.data(withJSONObject: ["project": project, "file": file], options: [.sortedKeys]),
              let payload = String(data: data, encoding: .utf8) else { return nil }
        // Pass an argv value, not shell text. JSON quoting preserves unusual folder names.
        let code = """
        (async()=>{const plugin=app.plugins.plugins["\(plugin.rawValue)"];
        if(!plugin||typeof plugin.handleOpen!=="function")throw new Error("\(plugin.rawValue) plugin unavailable");
        await plugin.handleOpen(\(payload));return true})()
        """
        return ["vault=\(vault)", "eval", "code=\(code)"]
    }
}

/// This Mac's Obsidian vaults, where a remote host's projects and notes are opened (#276).
/// The owner syncs their vault to the remote host, so a folder sits at the same path
/// inside the vault on both machines, whatever each vault's own folder is called.
public struct LocalObsidianVaults: Equatable {
    /// The vault that holds this Mac's projects folder. It's searched first, and it's
    /// where a project or note the sync hasn't brought over yet is expected.
    public let home: URL?
    /// The projects folder's path inside `home`.
    let projectsFolder: [String]
    /// `home`, then the other vaults Obsidian lists.
    public let all: [URL]

    /// `registered`: the vault folders in Obsidian's settings (`GoalArtifact.obsidianVaults()`).
    public init(projectRoot: String, registered: [String]) {
        let root = projectRoot.isEmpty ? nil : URL(fileURLWithPath: (projectRoot as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL
        let home = root.flatMap { ObsidianProjectTarget.vault(containing: $0) }
        self.home = home
        projectsFolder = root.flatMap { root in home.map { Array(root.pathComponents.dropFirst($0.pathComponents.count)) } } ?? []
        var all = home.map { [$0] } ?? []
        for path in registered {
            let vault = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            if !all.contains(vault) { all.append(vault) }
        }
        self.all = all
    }

    public enum ProjectMatch: Equatable {
        /// The project's folder on this Mac.
        case found(String)
        /// Not on this Mac yet: where it would be.
        case missing(expected: String)
        /// No vault on this Mac has a place for it.
        case notFound
    }
    /// Where the remote project at `remotePath` is on this Mac: the longest end of its path
    /// that is a folder in one of these vaults, `home` first. While none is, it's expected in
    /// this Mac's projects folder, when the remote one is at the same path in its vault.
    public func project(remotePath: String) -> ProjectMatch {
        let parts = Array(URL(fileURLWithPath: remotePath).standardizedFileURL.pathComponents.dropFirst())
        guard let name = parts.last else { return .notFound }
        for length in stride(from: parts.count, through: 1, by: -1) {
            let relative = parts.suffix(length).joined(separator: "/")
            for vault in all {
                let folder = vault.appendingPathComponent(relative)
                var directory: ObjCBool = false
                if FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue { return .found(folder.path) }
            }
        }
        guard let home, parts.dropLast().reversed().starts(with: projectsFolder.reversed()) else { return .notFound }
        return .missing(expected: projectsFolder.reduce(home) { $0.appendingPathComponent($1) }.appendingPathComponent(name).path)
    }

    public enum NoteMatch: Equatable {
        /// Open the link as it is: not an Obsidian note link, or its vault is on this Mac.
        case unchanged
        /// The same note in a vault of this Mac.
        case found(URL)
        /// Its vault isn't on this Mac and `home` doesn't have the note yet: where it would be.
        case missing(vault: String, expected: String)
    }
    /// An `obsidian://open` link to a vault this Mac doesn't have, such as a remote host's
    /// copy of the vault: the same file in one of these vaults, `home` first.
    public func note(_ url: URL) -> NoteMatch {
        guard url.scheme?.lowercased() == "obsidian", url.host == "open", var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let vault = parts.queryItems?.first(where: { $0.name == "vault" })?.value,
              let file = parts.queryItems?.first(where: { $0.name == "file" })?.value, !file.isEmpty,
              !all.contains(where: { $0.lastPathComponent == vault }) else { return .unchanged }
        let names = (file as NSString).pathExtension.isEmpty ? [file + ".md", file] : [file]
        for local in all {
            for name in names {
                let path = local.appendingPathComponent(name).standardizedFileURL
                var directory: ObjCBool = false
                guard path.path.hasPrefix(local.path + "/"), FileManager.default.fileExists(atPath: path.path, isDirectory: &directory), !directory.boolValue else { continue }
                parts.queryItems = parts.queryItems?.map { $0.name == "vault" ? URLQueryItem(name: "vault", value: local.lastPathComponent) : $0 }
                return parts.url.map(NoteMatch.found) ?? .unchanged
            }
        }
        guard let home, case let expected = home.appendingPathComponent(names[0]).standardizedFileURL.path, expected.hasPrefix(home.path + "/") else { return .unchanged }
        return .missing(vault: vault, expected: expected)
    }
}
