import Foundation
import YmuxProtocol

public struct GoalLedgerEntry: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var author: String
    public var authorID: String
    public var kind: String
    public var body: String
    public var actions: [String] = []
    public var quotedAction: String?
    /// The fixed answers `actions` had when they were asked (#400), by text; the discussion shows
    /// them, and which one a reply chose, after the request is answered.
    public var actionChoices: [String: ActionChoices]?
    public var contextResends: [HostAPI.ContextResend]?
    /// The model its agent author had when it posted, as the session's `modelChoice` named it. The
    /// discussion labels the post with it, so changing the session's model later doesn't relabel
    /// earlier posts. Nil for people, ymux, agents on the provider's default model and posts from
    /// before it was recorded: those show no model rather than the session's current one.
    public var model: String?
    /// The agent that ymux sent the user's permission in this entry to (#477).
    var sentToSessionID: String?
    // Host-only correlation for a provider receipt that arrives after the post.
    var contextTurnID: String?
    /// A retry must not reopen a second time after the goal closes again and
    /// the bounded tool-result cache has dropped this receipt.
    var reopenCallID: String?
    public var createdAt = Date()
    public var revision: Int?
    public var editedAt: Date?
    public var deletedAt: Date?
    public init(id: String = UUID().uuidString, author: String, authorID: String, kind: String, body: String, actions: [String] = [], quotedAction: String? = nil, createdAt: Date = Date(), revision: Int? = nil, editedAt: Date? = nil, deletedAt: Date? = nil) {
        self.id = id; self.author = author; self.authorID = authorID; self.kind = kind; self.body = body; self.actions = actions
        self.quotedAction = quotedAction; self.createdAt = createdAt; self.revision = revision; self.editedAt = editedAt; self.deletedAt = deletedAt
    }
    /// What `model` records for a post by `session`.
    static func model(of session: Session?) -> String? { session?.modelChoice.flatMap { $0.model.isEmpty ? nil : $0.model } }
    public var canDelete: Bool { deletedAt == nil && ["reply", "message", "actions", "completion", "status", "note"].contains(kind) }
    public var canModify: Bool { deletedAt == nil && ["reply", "message", "note"].contains(kind) }
}

public struct GoalLedgerDraft: Codable, Equatable {
    public var text = ""
    public var action: String?
    public init(text: String = "", action: String? = nil) { self.text = text; self.action = action }
}

extension Goal {
    var ledgerDescription: String { detail.isEmpty ? title : detail }

    /// Keeps the card's identity and creation time while recording a new archive revision.
    mutating func syncLedgerDescription(now: Date) -> String? {
        guard let index = ledgerEntries?.firstIndex(where: { $0.kind == "description" && $0.authorID == "goal" }),
              var entry = ledgerEntries?[index], entry.body != ledgerDescription else { return nil }
        entry.body = ledgerDescription
        entry.editedAt = now
        entry.revision = (entry.revision ?? 0) + 1
        ledgerEntries?[index] = entry
        return entry.id
    }
}

@MainActor extension Coordinator {
    public func goalLedger(_ id: String) -> [GoalLedgerEntry] { view.goalLedger(id) }

    func initializeLedger(_ goal: inout Goal, now: Date = Date()) {
        SnapshotFormat.initializeLedger(&goal, snapshot: state, directory: directory, now: now)
    }

    public func ensureGoalLedger(_ id: String) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), var goal = state.goals?[i] else { throw YmuxError.message("Unknown goal") }
        // Only this goal's archive: a paste or a file attached here checked every goal's on the main
        // thread, up to half a second on a busy Mac with 200 goals (#432).
        guard goal.ledgerEntries == nil else { exportGoalLedgers(changedOnly: false, goalID: id); return }
        let before = state
        initializeLedger(&goal); state.goals?[i] = goal
        do { try persist("goal.ledger_initialized") } catch { state = before; throw error }
    }

    func appendGoalLedgerEvent(_ id: String, body: String, now: Date = Date(), bySystem: Bool = false, reopenCallID: String? = nil) {
        guard let i = state.goals?.firstIndex(where: { $0.id == id }), var goal = state.goals?[i] else { return }
        initializeLedger(&goal, now: now)
        var entry = GoalLedgerEntry(author: bySystem ? "ymux" : "You", authorID: bySystem ? "ymux" : "human", kind: "status", body: body, createdAt: now)
        entry.reopenCallID = reopenCallID
        goal.ledgerEntries?.append(entry)
        state.goals?[i] = goal
    }


    /// `requests`: what an app's `action` in `message` may name (`InlineAppFiles.prepare`).
    func recordGoalLedgerUpdate(_ goal: inout Goal, previous: Goal?, message: String?, requests: [String]? = nil, now: Date) {
        let session = state.sessions.first { $0.id == goal.managerID }
        let author = session?.title ?? "Manager"
        let dropped = (previous?.humanActions ?? []).filter { !goal.humanActions.contains($0) }
        // Rewording a request to review the same guide (a new version, say) asks nothing new (#246).
        let added = goal.humanActions.filter { action in
            guard !(previous?.humanActions ?? []).contains(action) else { return false }
            let guides = LedgerMarkdown.reviewGuideIDs(in: action)
            return guides.isEmpty || !guides.isSubset(of: dropped.reduce(into: Set<String>()) { $0.formUnion(LedgerMarkdown.reviewGuideIDs(in: $1)) })
        }
        let changedDescription = previous != nil && previous?.detail != goal.detail
        let finished = goal.status == "done" && previous?.status != "done"
        if let message, !message.isEmpty {
            // Its apps' files are copied into the discussion's folder now (#356), on the host that owns the goal.
            let message = InlineAppFiles.prepare(message, directory: goal.ledgerDirectory.map { URL(fileURLWithPath: $0) }, namespace: goal.id, requests: requests)
            let entry = Self.asking(GoalLedgerEntry(author: author, authorID: goal.managerID, kind: "message", body: message, actions: added, createdAt: now), goal, by: session)
            goal.ledgerEntries?.append(entry)
        } else if !added.isEmpty || finished || changedDescription {
            // Not a prepared message: blocks in the agent's text here can't name an app's copy (#356).
            let body = InlineApp.strippingHostFields(finished ? "Goal completed.\n\n" + goal.completionEvidence : changedDescription ? "Updated goal description\n\n" + goal.detail : "Actions awaiting your response")
            let entry = Self.asking(GoalLedgerEntry(author: author, authorID: goal.managerID, kind: finished ? "status" : "message", body: body, actions: added, createdAt: now), goal, by: session)
            goal.ledgerEntries?.append(entry)
        }
    }
    /// An entry that asks its `actions`, with the fixed answers they have (#400), labeled with the model `session` posts with.
    private static func asking(_ entry: GoalLedgerEntry, _ goal: Goal, by session: Session?) -> GoalLedgerEntry {
        var entry = entry
        entry.model = GoalLedgerEntry.model(of: session)
        let choices = (goal.humanActionChoices ?? [:]).filter { entry.actions.contains($0.key) }
        entry.actionChoices = choices.isEmpty ? nil : choices
        return entry
    }

    /// `entryID`, when given, is the entry's ID: the host API derives it from a request ID so a retried command finds its entry.
    @discardableResult func appendHumanLedgerEntry(_ goalID: String, action: String?, reply: String?, now: Date, entryID: String? = nil) -> String? {
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), var goal = state.goals?[i] else { return nil }
        initializeLedger(&goal, now: now)
        let entry = GoalLedgerEntry(id: entryID ?? UUID().uuidString, author: "You", authorID: "human", kind: reply == nil ? "completion" : "reply", body: reply ?? "Marked this action complete.", quotedAction: action, createdAt: now)
        goal.ledgerEntries?.append(entry)
        state.goals?[i] = goal
        return entry.id
    }

    public func postGoalLedgerReply(_ id: String, text: String, action: String?, clearDraft: Bool) throws {
        let previous = ledgerDrafts[id]
        if clearDraft { ledgerDrafts[id] = GoalLedgerDraft() }
        do {
            if let action { try replyToHumanAction(id, action: action, text: text) }
            else { try sendGoalMessage(id, text: text) }
        } catch {
            if clearDraft { ledgerDrafts[id] = previous }
            throw error
        }
    }

    public func editGoalLedgerComment(_ goalID: String, entryID: String, text: String, expectedRevision: Int, now: Date = Date()) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 32000 else { throw YmuxError.message("Comments must contain 1–32,000 characters") }
        try changeGoalLedgerComment(goalID, entryID: entryID, expectedRevision: expectedRevision, text: text, now: now)
    }

    public func deleteGoalLedgerComment(_ goalID: String, entryID: String, expectedRevision: Int, now: Date = Date()) throws {
        try changeGoalLedgerComment(goalID, entryID: entryID, expectedRevision: expectedRevision, text: nil, now: now)
    }

    private func changeGoalLedgerComment(_ goalID: String, entryID: String, expectedRevision: Int, text: String?, now: Date) throws {
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }),
              let j = state.goals?[i].ledgerEntries?.firstIndex(where: { $0.id == entryID }),
              let entry = state.goals?[i].ledgerEntries?[j], text == nil ? entry.canDelete : entry.canModify else { throw YmuxError.message("This comment is no longer available to edit or delete") }
        guard (entry.revision ?? 0) == expectedRevision else { throw YmuxError.message("This comment changed. Reopen it before saving your edit.") }
        if let text, text == entry.body { return }
        // An agent's apps (#356): an edit keeps the copies its blocks still name; deleting removes them.
        // Copies another live entry still names stay (none should: only ymux writes snapshots).
        let assets = goalLedgerURL(goalID)?.deletingLastPathComponent()
        let others = Set((state.goals?[i].ledgerEntries ?? []).filter { $0.id != entryID && $0.deletedAt == nil }.flatMap { InlineApp.snapshots(in: $0.body) })
        let text = text.map { entry.authorID == "human" ? $0 : InlineAppFiles.reconcile(original: entry.body, edited: $0, directory: assets, keeping: others) }
        if text == nil, entry.authorID != "human" { InlineAppFiles.removeAll(in: entry.body, directory: assets, keeping: others) }
        let before = state.goals
        state.goals?[i].ledgerEntries?[j].body = text ?? ""
        state.goals?[i].ledgerEntries?[j].revision = (entry.revision ?? 0) + 1
        if text == nil { state.goals?[i].ledgerEntries?[j].deletedAt = now }
        else { state.goals?[i].ledgerEntries?[j].editedAt = now }
        state.goals?[i].revision += 1; state.goals?[i].updatedAt = now
        do { try persist(text == nil ? "goal.comment_deleted" : "goal.comment_edited") } catch { state.goals = before; throw error }
        ledgerEntryChanged?(goalID, entryID)
    }

    public func goalLedgerDraft(_ id: String) -> GoalLedgerDraft { tracking.access(.host); return ledgerDrafts[id] ?? GoalLedgerDraft() }

    /// The editor calls this directly from its binding setter so even a quit
    /// before the next SwiftUI render retains the latest accepted keystroke.
    public func stageGoalLedgerDraft(_ id: String, draft: GoalLedgerDraft) {
        guard state.goals?.contains(where: { $0.id == id }) == true, ledgerDrafts[id] != draft else { return }
        let began = (ledgerDrafts[id]?.text ?? "").isEmpty && !draft.text.isEmpty
        ledgerDrafts[id] = draft
        scheduleDraftSave()
        if began { wakeAheadOfReply(id) }
    }

    func scheduleDraftSave() {
        ledgerDraftsDirty = true
        // Coalesce a burst without postponing saves indefinitely while typing.
        guard ledgerDraftSaveTask == nil else { return }
        ledgerDraftSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.ledgerDraftSaveTask = nil
            guard self.ledgerDraftsDirty else { return }
            self.persistDraftsInBackground()
        }
    }

    public func flushGoalLedgerDrafts() throws {
        guard ledgerDraftsDirty else { return }
        try persistDrafts()
    }

    public func saveGoalLedgerDraft(_ id: String, draft: GoalLedgerDraft) throws {
        guard state.goals?.contains(where: { $0.id == id }) == true else { return }
        let before = ledgerDrafts[id]
        ledgerDrafts[id] = draft
        do { try persist() } catch { ledgerDrafts[id] = before; throw error }
    }

    public func goalLedgerPage(_ id: String, managerID: String, afterID: String = "", beforeID: String = "", limit: Int = 10) throws -> Object {
        _ = try readableGoal(id, managerID: managerID)
        return try goalLedgerPage(id, afterID: afterID, beforeID: beforeID, limit: limit)
    }

    nonisolated static let ledgerPageLimit = 20

    /// Without a cursor this is the newest page: a long discussion's oldest entry is
    /// rarely what a reader needs, and forward paging made the newest one hundreds of
    /// calls away (#237). `before_id` pages back from there and `after_id` forward;
    /// entries are oldest first in every page. Callers check read access; side chats
    /// read only their own goal.
    func goalLedgerPage(_ id: String, afterID: String, beforeID: String = "", limit: Int) throws -> Object {
        guard afterID.isEmpty || beforeID.isEmpty else { throw YmuxError.message("Pass after_id or before_id, not both") }
        try ensureGoalLedger(id)
        let entries = goalLedger(id), size = max(1, min(Self.ledgerPageLimit, limit))
        func index(_ cursor: String) throws -> Int {
            guard let index = entries.firstIndex(where: { $0.id == cursor }) else { throw YmuxError.message("Unknown ledger cursor; read the newest page again") }
            return index
        }
        let range: Range<Int>
        if !afterID.isEmpty { let start = try index(afterID) + 1; range = start..<min(entries.count, start + size) }
        else if !beforeID.isEmpty { let end = try index(beforeID); range = max(0, end - size)..<end }
        else { range = max(0, entries.count - size)..<entries.count }
        let assets = goalLedgerURL(id)?.deletingLastPathComponent()
        var result: Object = ["goal_id": id, "entries": entries[range].map { Self.ledgerEntryInfo($0, attachments: assets) }, "total": entries.count,
                              "next_id": range.upperBound < entries.count && !range.isEmpty ? entries[range.upperBound - 1].id as Any : NSNull(),
                              "before_id": range.lowerBound > 0 && !range.isEmpty ? entries[range.lowerBound].id as Any : NSNull()]
        // The whole discussion can't arrive through this tool a page at a time; say where it can.
        var notes: [String] = []
        if afterID.isEmpty, beforeID.isEmpty, range.lowerBound > 0 { notes.append("These are the newest \(range.count) of \(entries.count) entries, oldest first; pass before_id to page back.") }
        if limit > Self.ledgerPageLimit { notes.append("A page holds at most \(Self.ledgerPageLimit) entries.") }
        if !notes.isEmpty {
            if let path = goalLedgerURL(id)?.path { notes.append("To search or read the whole discussion, use rg or tail on its Markdown archive: \(path)") }
            result["note"] = notes.joined(separator: " ")
        }
        return result
    }

    /// An entry for a tool result. With `attachments` (the discussion folder), an entry that
    /// links files there lists each one's `target` and absolute `path` in `attachments`, as
    /// `ymux_read_review_comment` does (#325), so the reader can open them.
    nonisolated static func ledgerEntryInfo(_ entry: GoalLedgerEntry, attachments: URL? = nil) -> Object {
        var info = ledgerEntryFields(entry)
        if entry.deletedAt == nil, let files = attachmentObjects(entry.body, directory: attachments) { info["attachments"] = files }
        return info
    }
    private nonisolated static func ledgerEntryFields(_ entry: GoalLedgerEntry) -> Object {
        var fields = baseLedgerEntryFields(entry)
        let choices = entry.actions.enumerated().compactMap { index, action in entry.actionChoices?[action].map { ["action": index, "options": $0.options] as Object } }
        if !choices.isEmpty { fields["action_choices"] = choices }
        return fields
    }
    private nonisolated static func baseLedgerEntryFields(_ entry: GoalLedgerEntry) -> Object {
        ["id": entry.id, "author": entry.author, "author_id": entry.authorID, "kind": entry.kind, "markdown": entry.body, "actions": entry.actions, "quoted_action": entry.quotedAction as Any? ?? NSNull(), "created_at": ISO8601DateFormatter().string(from: entry.createdAt), "revision": entry.revision ?? 0, "edited_at": entry.editedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(), "deleted_at": entry.deletedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(), "modified_by": entry.revision == nil || entry.kind == "description" ? NSNull() : "human"]
    }

    public func goalLedgerURL(_ id: String) -> URL? {
        state.goals?.first(where: { $0.id == id }).flatMap(ledgerURL)
    }
    private func ledgerURL(_ goal: Goal) -> URL? {
        guard UUID(uuidString: goal.id) != nil, let base = goal.ledgerDirectory, base.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: base).appendingPathComponent(goal.id + ".md")
    }

    /// SQLite commits user input and inbox delivery together. This append-only
    /// Markdown archive (including edit/deletion records) is retried independently; a filesystem failure cannot undo a sent reply.
    /// `changedOnly`, used after every save, skips goals whose discussion is unchanged
    /// since it was last exported, without checking their files, and writes in the
    /// background: building paths, checking files and rewriting a long discussion's
    /// archive on the main thread delayed typing (#121). A deleted archive is
    /// recreated on the goal's next change, on Retry, or at the next launch.
    /// Otherwise the export finishes before returning.
    public func exportGoalLedgers(changedOnly: Bool = false) { exportGoalLedgers(changedOnly: changedOnly, goalID: nil) }
    /// With `goalID`, only that goal's archive.
    func exportGoalLedgers(changedOnly: Bool, goalID: String?) {
        var jobs: [LedgerExporter.Job] = []
        for goal in state.goals ?? [] where goalID == nil || goal.id == goalID {
            // Only the host that owns a goal writes its archive: a vault synced between hosts
            // (#276) must never get two writers (#307). An arriving copy and a moved stub skip it.
            guard let entries = goal.ledgerEntries, goal.move == nil || goal.move?.stage == .leaving else { continue }
            if changedOnly, ledgerExported[goal.id] == entries, ledgerExportErrors[goal.id] == nil { continue }
            guard let url = ledgerURL(goal) else { continue }
            // Comparing arrays is O(1) when nothing changed (same storage) or when an
            // entry was added (different count).
            guard ledgerExported[goal.id] != entries || !FileManager.default.fileExists(atPath: url.path) else { continue }
            ledgerExported[goal.id] = entries
            jobs.append(LedgerExporter.Job(goalID: goal.id, title: goal.title, entries: entries, url: url))
        }
        guard !jobs.isEmpty else { return }
        if changedOnly {
            ledgerExporter.run(jobs) { [weak self] in DispatchQueue.main.async { self?.applyLedgerExports() } }
        } else {
            ledgerExporter.runNow(jobs); applyLedgerExports()
        }
    }
    /// Waits for background archive writes and applies their results.
    public func flushLedgerExports() { ledgerExporter.flush(); applyLedgerExports() }
    private func applyLedgerExports() {
        var errors = ledgerExportErrors
        for result in ledgerExporter.takeResults() {
            if let error = result.error { errors[result.goalID] = error; ledgerExported[result.goalID] = nil }
            else { errors.removeValue(forKey: result.goalID) }
        }
        if errors != ledgerExportErrors { ledgerExportErrors = errors }
    }
    nonisolated static func writeLedgerArchive(_ job: LedgerExporter.Job, markers: inout [String: (size: Int, modified: Date, markers: Set<String>)]) throws {
        let base = job.url.deletingLastPathComponent()
        try createLedgerDirectory(base)
        guard !((try? job.url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false) else { throw YmuxError.message("Ledger path is a symbolic link") }
        let marker = "<!-- ymux-goal-ledger:v1 id=\(job.goalID) -->"
        var document: String
        if FileManager.default.fileExists(atPath: job.url.path) {
            document = try String(contentsOf: job.url, encoding: .utf8)
            guard document.hasPrefix(marker) else { throw YmuxError.message("An unrelated file occupies the ledger path") }
        } else { document = marker + "\n# " + job.title.replacingOccurrences(of: "\n", with: " ") + "\n\nGoal ID: `\(job.goalID)`\n\n" }
        var added = false
        // One pass collects the markers already written; searching the whole
        // document once per entry made large discussions quadratic (#121).
        var written: Set<String>
        if let cached = markers[job.goalID], let attributes = try? FileManager.default.attributesOfItem(atPath: job.url.path),
           (attributes[.size] as? NSNumber)?.intValue == cached.size, attributes[.modificationDate] as? Date == cached.modified {
            written = cached.markers
        } else { written = Self.entryMarkers(in: document) }
        let dates = ISO8601DateFormatter()
        for entry in job.entries {
            let entryMarker = "<!-- ymux-entry:\(entry.id) -->"
            let revisionMarker = "<!-- ymux-entry:\(entry.id):revision:\(entry.revision ?? 0) -->"
            let marker = (entry.revision ?? 0) > 0 ? revisionMarker : entryMarker
            guard !written.contains(marker) else { continue }
            let existed = written.contains(entryMarker)
            document += "\n\n" + (existed ? "" : entryMarker + "\n")
            if (entry.revision ?? 0) > 0 { document += revisionMarker + "\n" }
            written.insert(entryMarker); written.insert(marker)
            if entry.kind == "description", let edited = entry.editedAt {
                document += "## Goal description edited · " + dates.string(from: edited) + "\n\n"
            } else if existed {
                document += "## Comment " + (entry.deletedAt == nil ? "edited" : "deleted") + " by you · " + dates.string(from: entry.deletedAt ?? entry.editedAt ?? entry.createdAt) + "\n\nComment ID: `\(entry.id)` · Original author: " + entry.author.replacingOccurrences(of: "\n", with: " ") + "\n\n"
            } else {
                document += "## " + entry.author.replacingOccurrences(of: "\n", with: " ") + " · " + dates.string(from: entry.createdAt) + "\n\n"
                if entry.editedAt != nil { document += "Edited by you.\n\n" }
            }
            if entry.deletedAt != nil { document += "Comment deleted. Earlier archive history is retained.\n" }
            else {
                if let action = entry.quotedAction { document += action.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n") + "\n\n" }
                document += entry.body + "\n"
            }
            for action in entry.actions {
                document += "\n- " + action.replacingOccurrences(of: "\n", with: "\n  ") + "\n"
                if let choices = entry.actionChoices?[action] { document += "  Options: " + choices.options.joined(separator: " · ") + "\n" }
            }
            added = true
        }
        if added { try document.write(to: job.url, atomically: true, encoding: .utf8) }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: job.url.path), let size = (attributes[.size] as? NSNumber)?.intValue, let modified = attributes[.modificationDate] as? Date {
            markers[job.goalID] = (size, modified, written)
        } else { markers[job.goalID] = nil }
    }
    nonisolated private static func createLedgerDirectory(_ directory: URL) throws {
        for url in [directory, directory.deletingLastPathComponent()] {
            guard !((try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false) else { throw YmuxError.message("Archive directories must not be symbolic links") }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Every `<!-- ymux-entry:… -->` marker in an exported ledger.
    nonisolated static func entryMarkers(in document: String) -> Set<String> {
        var markers = Set<String>()
        // The standard library's `firstRange(of:)`: Foundation's `range(of:)` on a
        // substring bridges the whole document each call, which made this quadratic.
        var rest = document[...]
        while let start = rest.firstRange(of: "<!-- ymux-entry:") {
            guard let end = rest[start.upperBound...].firstRange(of: " -->") else { break }
            // An unterminated marker-like text must not swallow the next real marker.
            if let inner = rest[start.upperBound..<end.lowerBound].firstRange(of: "<!-- ymux-entry:") { rest = rest[inner.lowerBound...]; continue }
            markers.insert(String(rest[start.lowerBound..<end.upperBound]))
            rest = rest[end.upperBound...]
        }
        return markers
    }

    /// The folder a goal's attachments are stored under, created with its ledger.
    /// YmuxMac's `importGoalLedger…` functions read attachments into it.
    public func goalLedgerAttachmentDirectory(_ id: String) throws -> URL {
        try ensureGoalLedger(id)
        guard let base = goalLedgerURL(id)?.deletingLastPathComponent() else { throw YmuxError.message("Ledger path is unavailable") }
        return base
    }
}

public extension SnapshotFormat {
    static func initializeLedger(_ goal: inout Goal, snapshot: Snapshot, directory: URL, now: Date) {
        guard goal.ledgerEntries == nil else { return }
        let manager = snapshot.sessions.first { $0.id == (goal.originManagerID ?? goal.managerID) }
        let projectID = goal.automaticOwner == true ? goal.projectIDs?.first : manager?.projectID
        let project = projectID.map { URL(fileURLWithPath: $0) }
        var isDirectory: ObjCBool = false
        let base: URL
        if let project, project.path.hasPrefix("/"), projectID?.hasPrefix("/") == true,
           FileManager.default.fileExists(atPath: project.path, isDirectory: &isDirectory), isDirectory.boolValue {
            base = project.resolvingSymlinksInPath().appendingPathComponent("_ymux/goals")
        } else { base = directory.resolvingSymlinksInPath().appendingPathComponent("goal-ledgers") }
        goal.ledgerDirectory = base.path
        goal.ledgerEntries = [GoalLedgerEntry(author: "Goal", authorID: "goal", kind: "description", body: goal.ledgerDescription, createdAt: now)]
        if !goal.humanActions.isEmpty {
            var entry = GoalLedgerEntry(author: goal.managerID.isEmpty ? "You" : (manager?.title ?? "Manager"), authorID: goal.managerID.isEmpty ? "human" : goal.managerID, kind: "actions", body: "Actions awaiting your response", actions: goal.humanActions, createdAt: now)
            // A request's fixed answers (#400), as a new goal asks with them.
            entry.actionChoices = goal.humanActionChoices.flatMap { $0.isEmpty ? nil : $0 }
            let goalManagerID = goal.managerID
            entry.model = GoalLedgerEntry.model(of: snapshot.sessions.first { $0.id == goalManagerID })
            goal.ledgerEntries?.append(entry)
        }
    }

}

/// Writes goal discussion archives in order on a background queue (#121).
public final class LedgerExporter: @unchecked Sendable {
    struct Job: @unchecked Sendable {
        let goalID: String, title: String, entries: [GoalLedgerEntry], url: URL
    }
    struct Result { let goalID: String; let error: String? }
    private let queue = DispatchQueue(label: "dev.yixunx.ymux.ledger-export")
    private let lock = NSLock()
    private var results: [Result] = []
    /// Markers per exported file; used on `queue` only.
    private var markers: [String: (size: Int, modified: Date, markers: Set<String>)] = [:]
    func run(_ jobs: [Job], finished: @escaping @Sendable () -> Void) {
        queue.async { [self] in perform(jobs); finished() }
    }
    func runNow(_ jobs: [Job]) { queue.sync { perform(jobs) } }
    func flush() { queue.sync {} }
    func takeResults() -> [Result] {
        lock.lock(); defer { lock.unlock() }
        let taken = results; results = []
        return taken
    }
    private func perform(_ jobs: [Job]) {
        var done: [Result] = []
        for job in jobs {
            do { try Coordinator.writeLedgerArchive(job, markers: &markers); done.append(Result(goalID: job.goalID, error: nil)) }
            catch { markers[job.goalID] = nil; done.append(Result(goalID: job.goalID, error: error.localizedDescription)) }
        }
        lock.lock(); results += done; lock.unlock()
    }
}

extension WorkspaceView {
    /// A body that reads it redraws when this goal's discussion changes.
    public func goalLedger(_ id: String) -> [GoalLedgerEntry] { derived("goalLedger", id) { $0.indexedGoal(id)?.ledgerEntries ?? [] } }
}
