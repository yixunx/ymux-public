import Foundation
import YmuxPrompts
import YmuxProtocol

/// The owning host's side of inline apps (#356; `InlineApp` in YmuxProtocol has the format).
///
/// - Saving an agent's entry (a goal's `ledger_message`, the goal manager's or quick chat's
///   final answer) copies each block's file into the discussion's folder,
///   `assets/<namespace>/<UUID>/app.html`, and writes that path into the block (`snapshot`), or
///   why it couldn't (`error`). Only the host that owns the discussion copies: the agent's path
///   is a path on that host.
/// - The app's state is `state.json` beside its copy. It goes with the entry: an edit that
///   changes the block starts it over, deleting the entry removes the copy and the state, and so
///   does clearing the goal manager's or quick chat's discussion.
/// - Reload app source copies the file again into a new folder and points the block at it.
public enum InlineAppFiles {
    /// Reads an app's source as artifacts are read (`goal.attachment`'s `artifact`): an absolute
    /// path without `.` or `..`, a regular `.html` or `.htm` file, no symbolic link anywhere in
    /// the path, at most `InlineApp.maximumHTMLBytes`.
    public static func readSource(_ path: String) throws -> Data {
        guard path.hasPrefix("/"), path.utf8.count <= 4096, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw InlineAppError("The app's path must be an absolute path on this host")
        }
        let parts = path.split(separator: "/")
        guard !parts.contains(".."), !parts.contains("."), !path.contains("//"), !path.hasSuffix("/") || path == "/" else {
            throw InlineAppError("The app's path must not contain `.`, `..` or empty parts")
        }
        guard ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) else { throw InlineAppError("The app must be an .html file") }
        var prefix = ""
        for part in parts {
            prefix += "/" + part
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: prefix) else { throw InlineAppError("The app's file doesn't exist: \(path)") }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                throw InlineAppError("The app's path goes through a symbolic link (\(prefix)). Use the file's real path" + (real != path ? ", for example \(Self.realPath(path) ?? real)" : ""))
            }
        }
        // What's read is what was checked: the file itself (not a link put there since), opened
        // without waiting on a FIFO, a regular file by its descriptor, and never more than the limit.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw InlineAppError("The app's file can't be read: \(path)") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw InlineAppError("The app's path isn't a regular file") }
        guard Int(info.st_size) <= InlineApp.maximumHTMLBytes else { throw InlineAppError("The app is larger than 10 MiB") }
        let data = try handle.read(upToCount: InlineApp.maximumHTMLBytes + 1) ?? Data()
        guard data.count <= InlineApp.maximumHTMLBytes else { throw InlineAppError("The app is larger than 10 MiB") }
        guard !data.isEmpty else { throw InlineAppError("The app's file is empty") }
        return data
    }
    /// The path with every symbolic link resolved, as `realpath` gives it (Foundation's
    /// `resolvingSymlinksInPath` drops a leading `/private` on macOS).
    public static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The file `relative` (a snapshot's or state's path) names in `directory`, refusing symbolic
    /// links below `directory`. The file needn't exist.
    static func file(_ relative: String, directory: URL) -> URL? {
        let parts = relative.split(separator: "/").map(String.init)
        guard parts.count == 4, parts[0] == "assets", UUID(uuidString: parts[1]) != nil, UUID(uuidString: parts[2]) != nil,
              [InlineApp.snapshotName, InlineApp.stateName].contains(parts[3]) else { return nil }
        var url = directory
        for part in parts {
            url.appendPathComponent(part)
            if let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType, type == .typeSymbolicLink { return nil }
        }
        return url
    }

    /// Copies `data` into `directory` as a new snapshot and returns its path, `assets/<namespace>/<UUID>/app.html`.
    static func storeSnapshot(_ data: Data, directory: URL, namespace: String) throws -> String {
        guard UUID(uuidString: namespace) != nil else { throw InlineAppError("Invalid discussion identifier") }
        let relative = "assets/" + namespace + "/" + UUID().uuidString + "/" + InlineApp.snapshotName
        guard let file = Self.file(relative, directory: directory) else { throw InlineAppError("The discussion's folder can't hold apps") }
        for url in [directory, directory.appendingPathComponent("assets"), directory.appendingPathComponent("assets/" + namespace)] {
            if (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeSymbolicLink { throw InlineAppError("The discussion's folder must not be a symbolic link") }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return relative
    }

    /// Removes a snapshot's folder (the copy and its state), and the namespace folder when that
    /// leaves it empty.
    static func removeSnapshot(_ snapshot: String, directory: URL) {
        guard let file = Self.file(snapshot, directory: directory) else { return }
        let folder = file.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: folder)
        let namespace = folder.deletingLastPathComponent()
        if (try? FileManager.default.contentsOfDirectory(atPath: namespace.path))?.isEmpty == true { try? FileManager.default.removeItem(at: namespace) }
    }

    /// An agent's new entry with each block's file copied. Snapshots and errors an agent wrote
    /// are replaced; a block without a file, or past `maximumAppsPerEntry`, gets an `error`.
    /// `requests` are a goal's lead's: the call's `human_actions` line by line ("" for a line the
    /// goal doesn't keep open), or the goal's list when the call has none. A block's `action`
    /// names one of them, whose text becomes its `request` (#484); without `requests` it has none.
    /// Without `directory`, or without blocks, the text is unchanged.
    public static func prepare(_ markdown: String, directory: URL?, namespace: String, requests: [String]? = nil, sharedApps: [String: String] = [:]) -> String {
        guard let directory, InlineApp.mayContainBlock(markdown) else { return markdown }
        return InlineApp.rewriting(markdown) { fence in
            guard var block = fence.block else { return nil }
            block.snapshot = nil; block.error = nil
            block.request = request(block, in: requests)
            guard fence.index < InlineApp.maximumAppsPerEntry else { block.error = "A message can show at most \(InlineApp.maximumAppsPerEntry) apps"; return block }
            if let shared = sharedApps[block.path] { block.snapshot = shared; return block }
            do { block.snapshot = try storeSnapshot(try readSource(block.path), directory: directory, namespace: namespace) }
            catch { block.error = error.localizedDescription }
            return block
        }
    }

    private static func request(_ block: InlineApp.Block, in requests: [String]?) -> String? {
        guard let requests, let index = block.action, requests.indices.contains(index), !requests[index].isEmpty else { return nil }
        return requests[index]
    }
    /// For `ymux_update_goal`'s result: the blocks in the lead's `markdown` whose `action` names no
    /// request in `requests` (as in `prepare`), so their Send is an ordinary reply.
    static func unlinkedActions(in markdown: String, requests: [String]) -> [String] {
        InlineApp.fences(in: markdown).compactMap { fence in
            guard let object = (try? JSONSerialization.jsonObject(with: Data(fence.json.utf8))) as? [String: Any], object["action"] != nil,
                  fence.block.map({ request($0, in: requests) == nil }) ?? false else { return nil }
            return "app \(fence.index): action must be the index of a line in human_actions; its Send is an ordinary reply"
        }
    }

    /// `edited`, the user's new text for an agent's entry whose text was `original`: a block keeps
    /// its snapshot only when it names one `original` had; a changed block keeps the copy but its
    /// state starts over. Copies nothing names any more are removed. An edit never copies files.
    static func reconcile(original: String, edited: String, directory: URL?, keeping others: Set<String> = []) -> String {
        let before = InlineApp.fences(in: original).compactMap(\.block).filter { $0.snapshot.map(InlineApp.isSnapshotPath) == true }
        guard !before.isEmpty || InlineApp.mayContainBlock(edited) else { return edited }
        var kept = Set<String>()
        let result = InlineApp.rewriting(edited) { fence in
            guard var block = fence.block, let snapshot = block.snapshot else { return nil }
            guard let old = before.first(where: { $0.snapshot == snapshot }), !kept.contains(snapshot) else {
                block.snapshot = nil
                if block.error == nil { block.error = "Edited in; ask the agent to post the app again" }
                return block
            }
            kept.insert(snapshot)
            if old.authored != block.authored, !others.contains(snapshot), let directory, let state = InlineApp.statePath(forSnapshot: snapshot), let file = Self.file(state, directory: directory) {
                try? FileManager.default.removeItem(at: file)
            }
            return nil
        }
        if let directory { for snapshot in Set(before.compactMap(\.snapshot)).subtracting(kept).subtracting(others) { removeSnapshot(snapshot, directory: directory) } }
        return result
    }

    /// Removes the copies (and states) of every block in `markdown`.
    static func removeAll(in markdown: String, directory: URL?, keeping others: Set<String> = []) {
        guard let directory else { return }
        for snapshot in InlineApp.snapshots(in: markdown) where !others.contains(snapshot) { removeSnapshot(snapshot, directory: directory) }
    }

    /// The app's saved state, or nil when it has saved none.
    static func readState(snapshot: String, directory: URL) throws -> String? {
        guard let path = InlineApp.statePath(forSnapshot: snapshot), let file = Self.file(path, directory: directory) else { throw InlineAppError("The app has no snapshot") }
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file)
        guard data.count <= InlineApp.maximumStateBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// Replaces the app's state (nil removes it). The snapshot must exist: a deleted entry's app can't save.
    static func writeState(_ state: String?, snapshot: String, directory: URL) throws {
        guard let path = InlineApp.statePath(forSnapshot: snapshot), let file = Self.file(path, directory: directory),
              let copy = Self.file(snapshot, directory: directory), FileManager.default.fileExists(atPath: copy.path) else { throw InlineAppError("The app's snapshot is gone") }
        guard let state else { try? FileManager.default.removeItem(at: file); return }
        guard InlineApp.validState(state) else { throw InlineAppError("An app's state must be JSON of at most 256 KiB") }
        try Data(state.utf8).write(to: file, options: .atomic)
    }
}

extension InlineAppFiles {
    /// What an agent needs to show an app (#356; docs/inline-apps.md), which `ymux_guide` returns
    /// for topic inline_apps (#394). `place` is where the block goes: "ledger_message" for a goal's
    /// lead, "your final answer" for quick chat.
    public static func agentGuide(_ place: String, artifacts: Bool = true) -> String {
        // An app in a goal's `ledger_message` can answer a request there (#484).
        Prompt.inlineAppsGuide.text(guideValues.merging(["app_artifacts": .flag(artifacts), "place": .text(place), "answers_requests": .flag(place.contains("ledger_message"))]) { $1 })
    }
    /// The guide's limits and API, which come from `InlineApp`, so it can't drift from what ymux
    /// accepts and what the page gets.
    static let guideValues: [String: PromptValue] = {
        let grouped = NumberFormatter(); grouped.numberStyle = .decimal; grouped.locale = Locale(identifier: "en_US")
        let characters = grouped.string(from: InlineApp.maximumMessageCharacters as NSNumber) ?? String(InlineApp.maximumMessageCharacters)
        return ["app_block": .text(InlineApp.language), "result_block": .text(InlineApp.resultLanguage), "theme_variables": .text(InlineApp.themeVariables.joined(separator: ", ")),
                "default_height": "\(InlineApp.defaultHeight)", "minimum_height": "\(InlineApp.heights.lowerBound)", "maximum_height": "\(InlineApp.heights.upperBound)",
                "state_kib": "\(InlineApp.maximumStateBytes / 1024)", "message_characters": .text(characters),
                "file_mib": "\(InlineApp.maximumHTMLBytes / 1024 / 1024)", "apps_per_message": "\(InlineApp.maximumAppsPerEntry)"]
    }()
}

extension LedgerMarkdown {
    /// The `assets/…` files an entry links that a client may read: its attachments, and for an
    /// agent's entry its apps' snapshots (#356).
    public static func readableTargets(_ entry: GoalLedgerEntry, surface: InlineApp.Surface) -> [String] {
        attachmentTargets(in: entry.body) + (InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind) ? InlineApp.snapshots(in: entry.body).filter { InlineApp.snapshot($0, belongsTo: surface) } : [])
    }
}

@MainActor extension WorkspaceHost {
    /// The request an app's confirmed Send answers (#484): the one its block names, while the
    /// goal is unfinished and still has it open. Nil makes the Send an ordinary reply.
    public func inlineAppRequest(_ goalID: String, block: InlineApp.Block) -> String? {
        guard let goal = view.state.goals?.first(where: { $0.id == goalID }), goal.status != "done" else { return nil }
        return block.openRequest(in: goal.humanActions)
    }
}

/// A Mac's or phone's way to an app's snapshot and state, on its own host or a remote one.
@MainActor public protocol InlineAppHost: AnyObject {
    /// Whether this host keeps apps' snapshots and states (a remote host needs feature `apps`).
    var supportsInlineApps: Bool { get }
    /// The snapshot's HTML.
    func inlineAppSnapshot(_ ref: InlineApp.Ref, snapshot: String) async throws -> Data
    func inlineAppState(_ ref: InlineApp.Ref) async throws -> String?
    func setInlineAppState(_ ref: InlineApp.Ref, snapshot: String, state: String?) async throws
    func reloadInlineApp(_ ref: InlineApp.Ref) async throws
}

@MainActor extension Coordinator: InlineAppHost {
    public var supportsInlineApps: Bool { true }

    /// The folder `surface`'s assets are in.
    func inlineAppDirectory(_ surface: InlineApp.Surface) -> URL? {
        switch surface {
        case .goal(let id): goalLedgerURL(id)?.deletingLastPathComponent()
        case .manager: discussionAttachmentDirectory(.goalManager)
        case .quickChat: discussionAttachmentDirectory(.quickChat)
        }
    }
    /// Resolve a live agent entry or a goal artifact to a block and its goal-scoped snapshot.
    func inlineAppEntry(_ ref: InlineApp.Ref) throws -> (entry: GoalLedgerEntry?, block: InlineApp.Block, snapshot: String, directory: URL) {
        if let id = ref.artifactID {
            guard case .goal(let goalID) = ref.surface,
                  let block = state.goals?.first(where: { $0.id == goalID })?.artifacts?.first(where: { $0.id == id })?.appBlock,
                  let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: ref.surface),
                  let directory = inlineAppDirectory(ref.surface) else { throw InlineAppError("This app is no longer in Artifacts") }
            return (nil, block, snapshot, directory)
        }
        let entries: [GoalLedgerEntry]
        switch ref.surface {
        case .goal(let id): entries = goalLedger(id)
        case .manager: entries = view.goalManagers.lazy.compactMap { self.view.discussionForManager($0.id)?.entries }.first { list in list.contains { $0.id == ref.entryID } } ?? []
        case .quickChat: entries = view.quickChats.lazy.compactMap { self.view.discussionForQuickChat($0.id)?.entries }.first { list in list.contains { $0.id == ref.entryID } } ?? []
        }
        // The past conversation being read (#479) shows its apps too.
        let past = ref.surface == .manager || ref.surface == .quickChat ? readPastEntries : []
        guard let entry = entries.first(where: { $0.id == ref.entryID && $0.deletedAt == nil }) ?? past.first(where: { $0.id == ref.entryID }), InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind),
              let fence = InlineApp.fences(in: entry.body).first(where: { $0.index == ref.index }), let block = fence.block,
              let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: ref.surface), let directory = inlineAppDirectory(ref.surface) else {
            throw InlineAppError("This app is no longer in the discussion")
        }
        return (entry, block, snapshot, directory)
    }
    public func inlineAppSnapshot(_ ref: InlineApp.Ref, snapshot: String) async throws -> Data {
        let app = try inlineAppEntry(ref)
        guard app.snapshot == snapshot, let file = InlineAppFiles.file(snapshot, directory: app.directory) else { throw InlineAppError("This app's snapshot changed") }
        return try Data(contentsOf: file)
    }
    public func inlineAppState(_ ref: InlineApp.Ref) async throws -> String? { try inlineAppStateNow(ref) }
    /// For fixtures: the state as it's saved now.
    public func inlineAppStateNowForProbe(_ ref: InlineApp.Ref) throws -> String? { try inlineAppStateNow(ref) }
    func inlineAppStateNow(_ ref: InlineApp.Ref) throws -> String? {
        let app = try inlineAppEntry(ref)
        return try InlineAppFiles.readState(snapshot: app.snapshot, directory: app.directory)
    }
    public func setInlineAppState(_ ref: InlineApp.Ref, snapshot: String, state: String?) async throws { try setInlineAppStateNow(ref, snapshot: snapshot, state: state) }
    func setInlineAppStateNow(_ ref: InlineApp.Ref, snapshot: String, state: String?) throws {
        let app = try inlineAppEntry(ref)
        guard app.snapshot == snapshot else { throw InlineAppError("This app was reloaded or changed; its state starts over") }
        try InlineAppFiles.writeState(state, snapshot: app.snapshot, directory: app.directory)
    }
    public func reloadInlineApp(_ ref: InlineApp.Ref) async throws { _ = try reloadInlineAppNow(ref) }
    /// Reload app source: copies the block's file again into a new snapshot, points the block at
    /// it and removes the old copy and its state. Returns the changed entry. A goal's entry gets a
    /// new revision, so every client redraws it.
    @discardableResult func reloadInlineAppNow(_ ref: InlineApp.Ref, now: Date = Date()) throws -> GoalLedgerEntry? {
        let app = try inlineAppEntry(ref)
        guard !readPastEntries.contains(where: { $0.id == ref.entryID }) else { throw InlineAppError("Restore this conversation to reload its apps") }
        let namespace: String
        switch ref.surface {
        case .goal(let id): namespace = id
        default: namespace = app.snapshot.split(separator: "/").dropFirst().first.map(String.init) ?? UUID().uuidString
        }
        let fresh = try InlineAppFiles.storeSnapshot(try InlineAppFiles.readSource(app.block.path), directory: app.directory, namespace: namespace)
        if case .goal(let goalID) = ref.surface {
            do {
                return try replaceGoalApp(goalID, old: app.snapshot, fresh: fresh, entryID: ref.entryID, now: now)
            } catch {
                InlineAppFiles.removeSnapshot(fresh, directory: app.directory)
                throw error
            }
        }
        guard var entry = app.entry else { throw InlineAppError("This app is no longer in the discussion") }
        entry.body = InlineApp.rewriting(entry.body) { fence in
            guard fence.index == ref.index, var block = fence.block else { return nil }
            block.snapshot = fresh; block.error = nil
            return block
        }
        let managerID = view.goalManagers.first { view.discussionForManager($0.id)?.entries.contains { $0.id == entry.id } == true }?.id
        let chatID = view.quickChats.first { view.discussionForQuickChat($0.id)?.entries.contains { $0.id == entry.id } == true }?.id
        guard let path = (ref.surface == .manager ? managerID : chatID).flatMap(discussionPath) else { throw InlineAppError("This app is no longer in the discussion") }
        guard var discussion = state[keyPath: path], let j = discussion.entries.firstIndex(where: { $0.id == entry.id }) else { throw InlineAppError("This app is no longer in the discussion") }
        entry.revision = (entry.revision ?? 0) + 1
        discussion.entries[j] = entry
        let before = state[keyPath: path]
        state[keyPath: path] = discussion
        do { try persist("discussion.app_reloaded") } catch { state[keyPath: path] = before; InlineAppFiles.removeSnapshot(fresh, directory: app.directory); throw error }
        InlineAppFiles.removeSnapshot(app.snapshot, directory: app.directory)
        return entry
    }

    /// Explicit Reload resets every live view of the selected snapshot together.
    private func replaceGoalApp(_ goalID: String, old: String, fresh: String, entryID: String, now: Date) throws -> GoalLedgerEntry? {
        try ensureGoalNotMoving(goalID)
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), var goal = state.goals?[i] else {
            throw InlineAppError("This goal is no longer available")
        }
        var changed: [GoalLedgerEntry] = []
        for (index, var entry) in (goal.ledgerEntries ?? []).enumerated() where entry.showsApps && InlineApp.snapshots(in: entry.body).contains(old) {
            entry.body = InlineApp.rewriting(entry.body) { fence in
                guard var block = fence.block, block.snapshot == old else { return nil }
                block.snapshot = fresh; block.error = nil
                return block
            }
            entry.revision = (entry.revision ?? 0) + 1
            goal.ledgerEntries?[index] = entry
            changed.append(entry)
        }
        for (index, artifact) in (goal.artifacts ?? []).enumerated() where artifact.appSnapshot == old {
            goal.artifacts?[index].appSnapshot = fresh
            goal.artifacts?[index].updatedAt = now
        }
        let before = state.goals
        goal.revision += 1; goal.updatedAt = now
        state.goals?[i] = goal
        do { try persist("goal.app_reloaded") } catch { state.goals = before; throw error }
        for entry in changed { ledgerEntryChanged?(goalID, entry.id) }
        discardUnusedApps([old], goalID: goalID)
        return changed.first { $0.id == entryID }
    }
}
