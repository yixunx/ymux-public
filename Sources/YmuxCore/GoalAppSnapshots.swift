import Foundation
import YmuxProtocol

/// Stages the copies for one goal update. A block posted in the same call uses the
/// staged copy. Failed updates roll back only files that this call created.
final class GoalAppSnapshots {
    private let goal: Goal
    private let directory: URL?
    private var created: [String] = []
    private(set) var shared: [String: String] = [:]
    private lazy var candidates: [InlineApp.Block] = {
        let artifacts = (goal.artifacts ?? []).compactMap(\.appBlock)
        let messages = (goal.ledgerEntries ?? []).reversed().filter(\.showsApps)
        return artifacts + messages.flatMap { InlineApp.fences(in: $0.body).compactMap(\.block) }
    }()

    init(_ goal: Goal) {
        self.goal = goal
        directory = goal.ledgerDirectory.map { URL(fileURLWithPath: $0) }
    }

    func resolve(_ path: String) throws -> InlineApp.Block {
        guard let directory else { throw InlineAppError("The goal has no app directory") }
        // A saved path is a reference, never an authorization to claim an arbitrary
        // attachment named app.html or to read another goal's state.
        let canonical = URL(fileURLWithPath: InlineAppFiles.realPath(directory.path) ?? directory.path)
        let prefix = path.hasPrefix(canonical.path + "/") ? canonical.path + "/" : directory.path + "/"
        let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        let direct = InlineApp.isSnapshotPath(relative)
        let source = direct ? nil : try InlineAppFiles.readSource(path)
        for block in candidates {
            guard let snapshot = block.snapshot, direct ? snapshot == relative : block.path == path,
                  InlineApp.snapshot(snapshot, belongsTo: .goal(goal.id)),
                  let file = InlineAppFiles.file(snapshot, directory: canonical),
                  let saved = try? InlineAppFiles.readSource(file.path),
                  source == nil || source == saved else { continue }
            shared[block.path] = snapshot
            return block
        }
        guard let source else { throw InlineAppError("Choose a live app snapshot from this goal") }
        let snapshot = try InlineAppFiles.storeSnapshot(source, directory: directory, namespace: goal.id)
        created.append(snapshot)
        shared[path] = snapshot
        return InlineApp.Block(path: path, snapshot: snapshot)
    }

    func rollback() {
        guard let directory else { return }
        for snapshot in created { InlineAppFiles.removeSnapshot(snapshot, directory: directory) }
    }
}

extension GoalLedgerEntry {
    var showsApps: Bool { deletedAt == nil && InlineApp.entryShowsApps(authorID: authorID, kind: kind) && InlineApp.mayContainBlock(body) }
}

extension Coordinator {
    /// A pending undo holds a reference just like a live artifact, but grants no API access.
    func retainedApps(_ goalID: String, excluding entryID: String? = nil) -> Set<String> {
        guard let goal = state.goals?.first(where: { $0.id == goalID }) else { return [] }
        var kept = Set((goal.artifacts ?? []).compactMap(\.appSnapshot))
        for entry in goal.ledgerEntries ?? [] where entry.id != entryID && entry.showsApps {
            kept.formUnion(InlineApp.snapshots(in: entry.body))
        }
        for removal in artifactRemovals.values where removal.goalID == goalID {
            if let snapshot = removal.artifact.appSnapshot { kept.insert(snapshot) }
        }
        return kept
    }

    func discardUnusedApps(_ snapshots: [String], goalID: String) {
        guard let directory = inlineAppDirectory(.goal(goalID)) else { return }
        let kept = retainedApps(goalID)
        for path in Set(snapshots).subtracting(kept) where InlineApp.snapshot(path, belongsTo: .goal(goalID)) {
            InlineAppFiles.removeSnapshot(path, directory: directory)
        }
    }
}
