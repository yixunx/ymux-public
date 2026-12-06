import Foundation

public enum ProjectCatalog {
    public static func load(rootPath: String, bindings: [String: [String]]) throws -> [Project] {
        if let problem = folderProblem(rootPath: rootPath) { throw YmuxError.message(problem) }
        let path = (rootPath as NSString).expandingTildeInPath
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        // Resolve links before checking their target type, including linked vault folders.
        var seen: Set<String> = []
        return urls.compactMap { url -> Project? in
            let target = url.resolvingSymlinksInPath()
            guard (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  seen.insert(target.path).inserted else { return nil }
            // One bounded read of PROJECT.md serves the icon guess and the goal line (#298),
            // refreshed on each discovery rather than on render or per tool call.
            let notes = ProjectNotes.read(target)
            return Project(name: url.lastPathComponent, path: target.path, workspaces: bindings[target.path] ?? [],
                           suggestedIconID: ProjectIcon.suggest(name: url.lastPathComponent, description: notes?.goal ?? "").id,
                           goalLine: notes.flatMap { ProjectNotes.goalLine($0.goal) }, folderModifiedAt: ProjectNotes.modified(target))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    /// What's wrong with the projects folder setting before trying to read it.
    public static func folderProblem(rootPath: String) -> String? {
        guard !rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Choose a folder for your projects. An empty folder works." }
        var isDirectory: ObjCBool = false
        let path = (rootPath as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return "Your projects folder doesn't exist: \(rootPath). Choose another folder." }
        return nil
    }
    public static func selection(current: String, preferred: String, projects: [Project]) -> String {
        if projects.contains(where: { $0.id == current }) { return current }
        if projects.contains(where: { $0.id == preferred }) { return preferred }
        return projects.first?.id ?? ""
    }
}
