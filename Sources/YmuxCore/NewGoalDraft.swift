import Foundation

public struct NewGoalDraft: Codable, Equatable {
    public var id = UUID().uuidString
    public var title = ""
    public var detail = ""
    public var project = ""
    public var additional: Set<String> = []
    public var workState = "agent"
    public var humanAction = ""
    public var modelSelection = ""
    /// With no project chosen, ask the lead agent to create a new one (#101).
    public var newProject: Bool?
    public var spunOffFrom: String?
    public init(project: String = "") { self.project = project }
    /// Whether this contains an intentional choice or user text (not just a generated ID).
    public var isEmpty: Bool {
        title.isEmpty && detail.isEmpty && project.isEmpty && additional.isEmpty && workState == "agent" &&
            humanAction.isEmpty && modelSelection.isEmpty && newProject != true && spunOffFrom == nil
    }
    /// Project paths and complete model-choice IDs are host-local; never guess by display name.
    public func reconciled(projectIDs: Set<String>, modelIDs: Set<String>) -> NewGoalDraft {
        var result = self
        let projects = ([project] + additional.sorted()).filter { !$0.isEmpty && projectIDs.contains($0) }
        result.project = projects.first ?? ""
        result.additional = Set(projects.dropFirst())
        if !modelIDs.contains(modelSelection) { result.modelSelection = "" }
        return result
    }
    public var hasAttachments: Bool { !LedgerMarkdown.attachmentTargets(in: detail).isEmpty }
    public var canCreate: Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.count <= 200 && detail.count <= 8000 && humanAction.count <= 2000 &&
            ["agent", "human"].contains(workState) && (workState != "human" || !humanAction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

@MainActor extension Coordinator {
    public func newGoalDraft() -> NewGoalDraft {
        tracking.access(.host)
        // A fresh draft lets the lead agent choose; the selected project is often unrelated (#102).
        return storedNewGoalDraft ?? NewGoalDraft()
    }
    public func stageNewGoalDraft(_ draft: NewGoalDraft) {
        guard storedNewGoalDraft != draft, !consumedNewGoalDraftIDs.contains(draft.id) else { return }
        storedNewGoalDraft = draft; scheduleDraftSave()
    }
    func startSideGoalDraft(from originID: String, projectIDs: [String]) throws {
        let previous = storedNewGoalDraft
        guard previous?.spunOffFrom != originID else { return }
        let recovered = state.recoveredNewGoalDrafts
        if let previous, !previous.isEmpty, recovered?[previous.id] == nil {
            if state.recoveredNewGoalDrafts == nil { state.recoveredNewGoalDrafts = [:] }
            state.recoveredNewGoalDrafts?[previous.id] = RecoveredNewGoalDraft(hostName: "Previous draft", draft: previous)
        }
        var draft = NewGoalDraft(project: projectIDs.first ?? "")
        draft.additional = Set(projectIDs.dropFirst())
        draft.spunOffFrom = originID
        storedNewGoalDraft = draft
        do { try persist() }
        catch { storedNewGoalDraft = previous; state.recoveredNewGoalDrafts = recovered; throw error }
        objectWillChange.send()
    }
    /// The draft stops being a side goal (#398): what was written, and its projects, stay.
    func detachSideGoalDraft() throws {
        guard let before = storedNewGoalDraft, before.spunOffFrom != nil else { return }
        var draft = before; draft.spunOffFrom = nil
        storedNewGoalDraft = draft
        do { try persist() } catch { storedNewGoalDraft = before; throw error }
        objectWillChange.send()
    }
    public func discardNewGoalDraft() throws {
        let before = storedNewGoalDraft; storedNewGoalDraft = nil
        do { try persist() } catch { storedNewGoalDraft = before; throw error }
        // Only remove this app-owned abandoned draft after its removal is durable.
        if let before, state.recoveredNewGoalDrafts?[before.id] == nil { try? FileManager.default.removeItem(at: newGoalDraftDirectory(before)) }
        if before != nil { objectWillChange.send() }
    }
    public func newGoalDraftDirectory(_ draft: NewGoalDraft) -> URL {
        // A decoded invalid ID cannot escape app-owned storage.
        let id = UUID(uuidString: draft.id)?.uuidString ?? "invalid-draft"
        return directory.resolvingSymlinksInPath().appendingPathComponent("new-goal-drafts").appendingPathComponent(id)
    }
    @discardableResult public func createGoal(from draft: NewGoalDraft) throws -> Goal {
        guard UUID(uuidString: draft.id) != nil, draft.canCreate, storedNewGoalDraft == draft else { throw YmuxError.message("Review the current goal draft before creating it") }
        let choice = availableModelChoices.first { $0.id == draft.modelSelection }
        guard draft.modelSelection.isEmpty || choice != nil else { throw YmuxError.message("Choose an available model") }
        let ids = draft.project.isEmpty ? [] : [draft.project] + draft.additional.filter { $0 != draft.project }.sorted()
        return try createGoal(title: draft.title, detail: draft.detail, projectIDs: ids,
                              workState: GoalWorkState(rawValue: draft.workState)!, humanAction: draft.humanAction,
                              modelChoice: choice, newProject: draft.project.isEmpty && draft.newProject == true, consumingDraft: draft,
                              background: false, spunOffFrom: draft.spunOffFrom)
    }
    func copyNewGoalAttachments(_ draft: NewGoalDraft, to goal: Goal) throws {
        guard let base = goal.ledgerDirectory else { throw YmuxError.message("Goal archive is unavailable") }
        let source = newGoalDraftDirectory(draft).appendingPathComponent("assets/" + draft.id)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let target = URL(fileURLWithPath: base).appendingPathComponent("assets/" + draft.id)
        // Reject symlinks in both source and destination paths, including nested files.
        func checkPath(_ url: URL, root: URL) throws {
            var part = url.standardizedFileURL
            while part.path != root.standardizedFileURL.path && part.path != "/" {
                if (try? part.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { throw YmuxError.message("Attachment paths must not contain symbolic links") }
                part.deleteLastPathComponent()
            }
        }
        // Validate below the already selected app/project root; system aliases
        // such as /var → /private/var are legitimate ancestors on macOS.
        let targetRoot = URL(fileURLWithPath: base).deletingLastPathComponent().deletingLastPathComponent()
        try checkPath(source, root: directory); try checkPath(target, root: targetRoot)
        guard let items = FileManager.default.enumerator(atPath: source.path) else { throw YmuxError.message("Cannot read draft attachments") }
        for case let relative as String in items {
            let file = source.appendingPathComponent(relative)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw YmuxError.message("Draft attachments must not contain symbolic links") }
            let destination = target.appendingPathComponent(relative)
            try checkPath(destination, root: targetRoot)
            if values.isDirectory == true { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) }
            else {
                guard values.isRegularFile == true else { throw YmuxError.message("Invalid draft attachment") }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destination.path) {
                    guard FileManager.default.contentsEqual(atPath: file.path, andPath: destination.path) else { throw YmuxError.message("A different attachment already exists at the destination") }
                } else { try FileManager.default.copyItem(at: file, to: destination) }
            }
        }
    }
}

/// An older Mac kept a separate new-goal draft in each RemoteHost cache. These backups
/// stay on this Mac, with their original attachment namespace, until explicitly recovered.
public struct RecoveredNewGoalDraft: Codable, Equatable {
    public var hostName: String
    public var draft: NewGoalDraft
    public init(hostName: String, draft: NewGoalDraft) { self.hostName = hostName; self.draft = draft }
}

@MainActor extension Coordinator {
    /// The app sets this up before connecting a remote. Copy before committing the import;
    /// leave the old cache and the current draft intact on failure. The saved draft ID is
    /// also the once-only migration marker, including after discard or successful creation.
    func importNewGoalDraft(_ draft: NewGoalDraft, hostName: String, directory source: URL) throws {
        guard !draft.isEmpty, state.recoveredNewGoalDrafts?[draft.id] == nil else { return }
        guard UUID(uuidString: draft.id) != nil else { throw YmuxError.message("Invalid saved goal draft") }
        let target = newGoalDraftDirectory(draft)
        try copyDraftFiles(from: source, to: target)
        let previous = storedNewGoalDraft, recovered = state.recoveredNewGoalDrafts
        if storedNewGoalDraft?.isEmpty != false { storedNewGoalDraft = draft }
        if state.recoveredNewGoalDrafts == nil { state.recoveredNewGoalDrafts = [:] }
        state.recoveredNewGoalDrafts?[draft.id] = RecoveredNewGoalDraft(hostName: hostName, draft: draft)
        do { try persist() }
        catch { storedNewGoalDraft = previous; state.recoveredNewGoalDrafts = recovered; throw error }
    }
    /// Use a copy: consuming or discarding it must leave the recovery backup's files intact.
    public func recoverNewGoalDraft(_ id: String) throws {
        guard let saved = state.recoveredNewGoalDrafts?[id] else { throw YmuxError.message("Saved draft is unavailable") }
        var copy = saved.draft; copy.id = UUID().uuidString
        copy.detail = copy.detail.replacingOccurrences(of: "assets/" + id + "/", with: "assets/" + copy.id + "/")
        let source = newGoalDraftDirectory(saved.draft).appendingPathComponent("assets/" + id)
        let target = newGoalDraftDirectory(copy).appendingPathComponent("assets/" + copy.id)
        try copyDraftFiles(from: source, to: target)
        let previous = storedNewGoalDraft
        storedNewGoalDraft = copy
        do { try persist() } catch { storedNewGoalDraft = previous; throw error }
        objectWillChange.send()
    }
    /// Clear only the exact draft accepted by the remote. A newer edit belongs to the user.
    func consumeNewGoalDraft(_ draft: NewGoalDraft) throws {
        guard storedNewGoalDraft == draft else { return }
        let before = storedNewGoalDraft; storedNewGoalDraft = nil
        do { try persistDrafts() } catch { storedNewGoalDraft = before; throw error }
        consumedNewGoalDraftIDs.insert(draft.id)
        // Imported originals are recovery backups as well as migration markers.
        if state.recoveredNewGoalDrafts?[draft.id] == nil { try? FileManager.default.removeItem(at: newGoalDraftDirectory(draft)) }
        objectWillChange.send()
    }
    private func copyDraftFiles(from source: URL, to target: URL) throws {
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        guard (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              target.resolvingSymlinksInPath().standardizedFileURL == target.standardizedFileURL else {
            throw YmuxError.message("Draft attachments must not contain symbolic links")
        }
        let source = source.resolvingSymlinksInPath()
        guard let files = FileManager.default.enumerator(atPath: source.path) else { throw YmuxError.message("Cannot read draft attachments") }
        for case let relative as String in files {
            let file = source.appendingPathComponent(relative)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else { throw YmuxError.message("Invalid draft attachment") }
            let destination = target.appendingPathComponent(relative)
            guard destination.resolvingSymlinksInPath().standardizedFileURL == destination.standardizedFileURL else { throw YmuxError.message("Invalid draft attachment destination") }
            if values.isDirectory == true { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) }
            else {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destination.path) {
                    guard FileManager.default.contentsEqual(atPath: file.path, andPath: destination.path) else { throw YmuxError.message("A different attachment already exists") }
                } else { try FileManager.default.copyItem(at: file, to: destination) }
            }
        }
    }
}

@MainActor extension WorkspaceHost {
    /// The editor calls this on a host change. Before a remote has its first catalog,
    /// preserve choices until it can validate them; creation validates again.
    public func reconciledNewGoalDraft() -> NewGoalDraft {
        let draft = newGoalDraft()
        if let remote = self as? RemoteHost, remote.updatedAt == nil { return draft }
        let next = draft.reconciled(projectIDs: Set(view.projects.map(\.id)), modelIDs: Set(view.availableModelChoices.map(\.id)))
        stageNewGoalDraft(next)
        return next
    }
}
