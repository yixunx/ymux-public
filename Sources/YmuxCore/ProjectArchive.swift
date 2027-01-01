import Foundation
import YmuxProtocol

/// Archiving projects (#298). An archived project stays in the catalog and on disk: its folder,
/// goal archives and links stay in place. PROJECT.md records its status. ymux leaves it out of the places
/// that offer projects for new work (New goal, quick chat, the other project pickers, the
/// goal manager's `ymux_list_projects`), and the user brings it back with Unarchive or by giving
/// a goal work in it. ymux never archives on its own; Settings → General's Tidy Up Projects lists
/// candidates (`tidyUpCandidates`) for the user to choose from.

/// Catalog discovery reads PROJECT.md for the goal and archive flag. Rendering uses the catalog.
struct ProjectNotes: Equatable {
    /// The "## Goal" section's text, whitespace collapsed; empty without one.
    var goal: String
    var archived: Bool
    static let readLimit = 16_384
    /// The goal line `ymux_list_projects` returns is at most this many characters.
    static let goalLineLimit = 240

    static func read(_ directory: URL) -> ProjectNotes? {
        let file = directory.appendingPathComponent("PROJECT.md")
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var data = (try? handle.read(upToCount: readLimit)) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        var header = ProjectFrontmatter(text)
        // A long YAML block can extend past the goal/icon preview. Grow only as needed.
        while header.unterminated, let more = try? handle.read(upToCount: data.count), !more.isEmpty {
            data.append(more)
            header = ProjectFrontmatter(String(decoding: data, as: UTF8.self))
        }
        return ProjectNotes(goal: goalSection(text), archived: header.archived)
    }
    static func goalSection(_ text: String) -> String {
        var inGoal = false, lines: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let heading = line.trimmingCharacters(in: .whitespaces)
            if heading.lowercased() == "## goal" { inGoal = true; continue }
            if inGoal && heading.hasPrefix("#") { break }
            if inGoal { lines.append(line) }
        }
        return lines.joined(separator: " ")
    }
    /// The goal on one line, at most `goalLineLimit` characters; nil when there's none.
    static func goalLine(_ goal: String) -> String? {
        let line = goal.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count <= goalLineLimit ? line : String(line.prefix(goalLineLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
    /// The newer of the folder's and its PROJECT.md's modification dates.
    static func modified(_ directory: URL) -> Date? {
        [directory.path, directory.appendingPathComponent("PROJECT.md").path]
            .compactMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }.max()
    }
}

/// How a project is used, from ymux's own records (#298).
public struct ProjectActivity: Equatable, Sendable {
    /// The newest of: a goal's discussion entry or completion, for each goal that lists the
    /// project (primary or not), and an update of a session that works in it. Nil when ymux has
    /// no goal or session for the project; then `lastActivity` falls back to the folder.
    public var lastRecorded: Date?
    /// `Project.folderModifiedAt`, used only when there's no record.
    public var folderModified: Date?
    /// Goals that list the project and aren't done (snoozed ones count).
    public var openGoals = 0
    public var doneGoals = 0
    public var lastActivity: Date? { lastRecorded ?? folderModified }
    /// True when `lastActivity` is the folder's date, not a ymux record.
    public var fromFolder: Bool { lastRecorded == nil && folderModified != nil }
    public init(lastRecorded: Date? = nil, folderModified: Date? = nil, openGoals: Int = 0, doneGoals: Int = 0) {
        self.lastRecorded = lastRecorded; self.folderModified = folderModified; self.openGoals = openGoals; self.doneGoals = doneGoals
    }
}

extension WorkspaceView {
    public func isProjectArchived(_ id: String) -> Bool { projects.first { $0.id == id }?.archived == true }
    /// The catalog without archived projects, in catalog order: what pickers offer.
    public var activeProjects: [Project] { projects.filter { $0.archived != true } }
    public var archivedCatalogProjects: [Project] { projects.filter { $0.archived == true } }

    /// Each catalog project's activity, in one pass over goals and sessions.
    public func projectActivity() -> [String: ProjectActivity] {
        var result: [String: ProjectActivity] = [:]
        for project in projects { result[project.id] = ProjectActivity(folderModified: project.folderModifiedAt) }
        func note(_ id: String, _ date: Date?) {
            guard let date, result[id] != nil else { return }
            if result[id]!.lastRecorded.map({ date > $0 }) ?? true { result[id]!.lastRecorded = date }
        }
        for goal in state.goals ?? [] {
            // A goal's own updatedAt also moves for bookkeeping, so it isn't used: entries
            // record posts, replies and status changes.
            let entry = goal.ledgerEntries?.last(where: { $0.deletedAt == nil })?.createdAt
            let date = [entry, goal.completedAt].compactMap { $0 }.max()
            for id in Set(goalProjectIDs(goal)) where result[id] != nil {
                note(id, date)
                if goal.status == "done" { result[id]!.doneGoals += 1 } else { result[id]!.openGoals += 1 }
            }
        }
        for session in state.sessions { note(session.projectID, session.updatedAt) }
        return result
    }

    /// Projects Tidy Up Projects suggests archiving: not archived, no open goal, and no activity
    /// for `idleDays` days. The goal manager's home, the quick chat project and projects an
    /// enabled scheduled goal creates goals in are in use, so they're never suggested.
    public func tidyUpCandidates(now: Date = Date(), idleDays: Int = 30) -> [(project: Project, activity: ProjectActivity)] {
        let activity = projectActivity(), cutoff = now.addingTimeInterval(-Double(idleDays) * 86_400)
        var inUse: Set<String> = [state.settings.metaProject]
        inUse.formUnion(quickChats.map(\.projectID))
        if let quick = state.settings.quickChatProjectID { inUse.insert(quick) }
        for schedule in state.scheduledGoals ?? [] where schedule.enabled { inUse.formUnion(schedule.projectIDs) }
        return projects.compactMap { project in
            guard project.archived != true, !inUse.contains(project.id), let a = activity[project.id], a.openGoals == 0,
                  a.lastActivity.map({ $0 < cutoff }) ?? true else { return nil }
            return (project, a)
        }.sorted { ($0.activity.lastActivity ?? .distantPast) < ($1.activity.lastActivity ?? .distantPast) }
    }
}

@MainActor extension Coordinator {
    public func isProjectArchived(_ id: String) -> Bool { view.isProjectArchived(id) }

    /// Only migrate IDs actually discovered under the configured projects root. Missing
    /// folders and failed writes stay pending for a later discovery.
    func migrateArchivedProjects(in catalog: inout [Project]) {
        guard let legacy = state.archivedProjects else { return }
        var pending = legacy
        for i in catalog.indices where legacy[catalog[i].id] != nil {
            do {
                if try ProjectStatusEdit.apply(catalog[i], archived: true) != nil {
                    catalog[i].folderModifiedAt = ProjectNotes.modified(URL(fileURLWithPath: catalog[i].path))
                }
                catalog[i].archived = true
                pending[catalog[i].id] = nil
            } catch { errorMessage = error.localizedDescription }
        }
        guard pending != legacy || pending.isEmpty else { return }
        state.archivedProjects = pending.isEmpty ? nil : pending
        do { try persist("project.archive_migrated") }
        catch {
            // A retry recognizes already archived notes and won't rewrite them.
            state.archivedProjects = legacy
            errorMessage = error.localizedDescription
        }
    }

    public func setProjectsArchived(_ ids: [String], archived: Bool) throws {
        guard !ids.isEmpty else { return }
        try saveProjectStatus(ids, archived: archived, event: archived ? "project.archived" : "project.unarchived")
    }
    public func setProjectArchived(_ id: String, archived: Bool) throws { try setProjectsArchived([id], archived: archived) }

    /// Save the enclosing operation together with any newly used projects. Existing goal
    /// associations don't bring an archived project back just because its goal was edited.
    func persist(_ event: String, unarchiving ids: [String], keeping previous: [String] = []) throws {
        let added = ids.filter { id in
            guard !previous.contains(id), let project = projects.first(where: { $0.id == id }) else { return false }
            // Recheck a recent manual edit, but don't require a full or writable note for
            // ordinary work in an active project.
            return project.archived == true || state.archivedProjects?[id] != nil ||
                ProjectNotes.read(URL(fileURLWithPath: project.path))?.archived == true
        }
        if added.isEmpty { try persist(event) }
        else { try saveProjectStatus(added, archived: false, event: event) }
    }

    /// No suspension between the first file change and the snapshot save. Publish the new
    /// catalog only on success. The caller rolls back its own goal/chat state on failure.
    private func saveProjectStatus(_ ids: [String], archived: Bool, event: String) throws {
        let legacy = state.archivedProjects
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        let indices = try unique.compactMap { id -> Int? in
            guard let i = projects.firstIndex(where: { $0.id == id }) else {
                // A legacy archive entry can still be cleared after its folder disappeared.
                if !archived, legacy?[id] != nil { return nil }
                throw YmuxError.message("Project \(id.debugDescription) is not in the catalog; use an id from ymux_list_projects")
            }
            return i
        }
        var edits: [ProjectStatusEdit] = []
        var updated = projects
        do {
            for i in indices {
                let project = projects[i]
                if let edit = try ProjectStatusEdit.apply(project, archived: archived) {
                    edits.append(edit)
                    updated[i].folderModifiedAt = ProjectNotes.modified(URL(fileURLWithPath: project.path))
                }
                updated[i].archived = archived ? true : nil
            }
            for id in unique where legacy?[id] != nil { state.archivedProjects?[id] = nil }
            if state.archivedProjects?.isEmpty == true { state.archivedProjects = nil }
            try persist(event)
        } catch {
            state.archivedProjects = legacy
            var failures: [String] = []
            for edit in edits.reversed() {
                do { try edit.undo() } catch { failures.append(error.localizedDescription) }
            }
            if !edits.isEmpty, discoveringProjects || !failures.isEmpty { discoverProjects() }
            if !failures.isEmpty {
                throw YmuxError.message("\(error.localizedDescription) Could not roll back PROJECT.md: \(failures.joined(separator: ", "))")
            }
            throw error
        }
        if updated != projects { projects = updated }
        // An in-flight scan may have read the previous status.
        if discoveringProjects && !edits.isEmpty { discoverProjects() }
    }

    /// `ymux_list_projects` (#298): routing data for each project, archived ones only on request.
    func listProjectsTool(args: Object) async -> [Object] {
        await discoverProjectsAsync()
        let includeArchived = args["include_archived"] as? Bool ?? false
        let activity = view.projectActivity()
        let formatter = HostISO8601()
        return projects.compactMap { project in
            let archived = project.archived == true
            guard includeArchived || !archived else { return nil }
            var item: Object = ["id": project.id, "name": project.name, "notesPath": project.path, "workspaces": project.workspaces,
                                "icon": projectIcon(project.id).id, "icon_chosen": projectIconIsChosen(project.id)]
            if let goal = project.goalLine { item["goal"] = goal }
            let a = activity[project.id] ?? ProjectActivity()
            if let last = a.lastActivity { item["last_activity"] = formatter.string(from: last) }
            if a.fromFolder { item["last_activity_source"] = "folder" }
            item["open_goals"] = a.openGoals
            if archived { item["archived"] = true }
            return item
        }
    }
    func setProjectArchivedTool(args: Object) throws -> Object {
        let id = string(args["project_id"])
        guard let archived = args["archived"] as? Bool else { throw YmuxError.message("Pass archived: true to archive, false to unarchive") }
        try setProjectArchived(id, archived: archived)
        return ["project_id": id, "archived": archived]
    }
}
