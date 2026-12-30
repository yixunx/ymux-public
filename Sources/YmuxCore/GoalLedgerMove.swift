import Foundation
import YmuxProtocol

@MainActor extension Coordinator {
    /// Files copied into a goal's new ledger folder before SQLite commits the new `ledgerDirectory`.
    /// Rolling back removes only what staging created; committing removes the old folder's copies.
    struct StagedLedgerMove {
        let goalID: String
        let oldDirectory: URL?
        let newDirectory: URL
        let previousLedgerDirectory: String?
        let oldAssetNamespaces: [String]
        let hadOldMarkdown: Bool
        let hadOldReviewMedia: Bool
        let createdFiles: [URL]
        let createdDirectories: [URL]
        let replacedMarkdownBackup: Data?
    }

    nonisolated private enum PathKind {
        case missing, file, directory, symlink, other
    }

    nonisolated private static func pathKind(_ url: URL) -> PathKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .symlink
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        default: return .other
        }
    }

    nonisolated static func ledgerMarker(for goalID: String) -> String {
        "<!-- ymux-goal-ledger:v1 id=\(goalID) -->"
    }

    /// Single-writer rule (#307): only the host that owns a goal touches its archive files.
    /// Arriving copies and moved stubs never read, write, move or delete ledger files.
    nonisolated static func hostOwnsLedger(_ goal: Goal) -> Bool {
        goal.move == nil || goal.move?.stage == .leaving
    }

    nonisolated static func fallbackLedgerDirectory(in dataDirectory: URL) -> URL {
        dataDirectory.resolvingSymlinksInPath().appendingPathComponent("goal-ledgers")
    }

    /// Resolves symlinks on the longest existing ancestor and standardizes the remainder,
    /// so paths match consistently across macOS and Linux even before leaf folders exist.
    nonisolated static func canonicalLedgerPath(_ path: String) -> String {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var suffix: [String] = []
        while url.path != "/", !FileManager.default.fileExists(atPath: url.path) {
            suffix.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
        var resolved = url.resolvingSymlinksInPath().standardizedFileURL
        for component in suffix.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    nonisolated static func isFallbackLedgerDirectory(_ path: String, dataDirectory: URL) -> Bool {
        canonicalLedgerPath(path) == canonicalLedgerPath(fallbackLedgerDirectory(in: dataDirectory).path)
    }

    /// The primary project's `<project>/_ymux/goals` folder when `projectIDs.first` names an existing directory.
    nonisolated static func primaryProjectLedgerDirectory(for goal: Goal) -> URL? {
        guard let projectID = goal.projectIDs?.first, projectID.hasPrefix("/") else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: projectID, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: projectID).resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("_ymux/goals")
    }

    /// Attachment namespaces owned by this goal: always its own ID, plus any draft UUID namespace
    /// copied from `NewGoalDraft` and linked in its description, entries, actions or unsent draft.
    nonisolated static func assetNamespaces(for goal: Goal, draftText: String?) -> [String] {
        var namespaces: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            guard UUID(uuidString: id) != nil, seen.insert(id).inserted else { return }
            namespaces.append(id)
        }
        add(goal.id)
        var texts = [goal.detail] + goal.humanActions
        if let entries = goal.ledgerEntries { texts += entries.map(\.body) }
        if let draftText, !draftText.isEmpty { texts.append(draftText) }
        for text in texts where text.contains("assets/") {
            for target in LedgerMarkdown.attachmentTargets(in: text) {
                let parts = target.split(separator: "/")
                if parts.count >= 3, parts[0] == "assets" { add(String(parts[1])) }
            }
        }
        return namespaces
    }

    private func otherGoalsReferenceAssetNamespace(_ namespace: String, excluding goalID: String) -> Bool {
        let prefix = "assets/\(namespace)/"
        for other in state.goals ?? [] where other.id != goalID {
            if other.id == namespace { return true }
            if other.detail.contains(prefix) { return true }
            if other.humanActions.contains(where: { $0.contains(prefix) }) { return true }
            if other.ledgerEntries?.contains(where: { $0.body.contains(prefix) }) == true { return true }
            if ledgerDrafts[other.id]?.text.contains(prefix) == true { return true }
        }
        return false
    }

    /// Clears exporter caches for `goalID` so the next export writes to the current `ledgerDirectory`.
    func resetLedgerExportState(for goalID: String) {
        ledgerExported[goalID] = nil
        ledgerExporter.invalidate(goalID: goalID)
    }

    /// Stages a goal's Markdown archive, attachments, inline-app snapshots/states and review media
    /// into its primary project's `_ymux/goals` folder and updates `goal.ledgerDirectory`.
    /// Call `commitLedgerMove` after SQLite persists, or `rollbackLedgerMove` if persistence fails.
    func stageLedgerMove(for goal: inout Goal, to explicitDestination: URL? = nil, flushPendingExports: Bool = true) throws -> StagedLedgerMove? {
        guard Self.hostOwnsLedger(goal), UUID(uuidString: goal.id) != nil else { return nil }
        guard let destination = explicitDestination ?? Self.primaryProjectLedgerDirectory(for: goal) else { return nil }
        if let current = goal.ledgerDirectory,
           Self.canonicalLedgerPath(current) == Self.canonicalLedgerPath(destination.path) {
            return nil
        }
        if flushPendingExports { flushLedgerExports() }

        let marker = Self.ledgerMarker(for: goal.id)
        let ymuxDir = destination.deletingLastPathComponent()
        try Self.validateTargetDirectory(ymuxDir)
        try Self.validateTargetDirectory(destination)

        let destinationMarkdown = destination.appendingPathComponent(goal.id + ".md")
        let existingDestinationMarkdown: Data?
        switch Self.pathKind(destinationMarkdown) {
        case .missing:
            existingDestinationMarkdown = nil
        case .symlink:
            throw YmuxError.message("Ledger path is a symbolic link")
        case .file:
            let data = try Data(contentsOf: destinationMarkdown)
            guard let text = String(data: data, encoding: .utf8), text.hasPrefix(marker) else {
                throw YmuxError.message("An unrelated file occupies the ledger path")
            }
            existingDestinationMarkdown = data
        case .directory, .other:
            throw YmuxError.message("An unrelated file occupies the ledger path")
        }

        let newAssetsRoot = destination.appendingPathComponent("assets")
        let newReviewMediaRoot = destination.appendingPathComponent("review-media")
        try Self.validateTargetDirectory(newAssetsRoot)
        try Self.validateTargetDirectory(newAssetsRoot.appendingPathComponent(goal.id))
        try Self.validateTargetDirectory(newReviewMediaRoot)
        try Self.validateTargetDirectory(newReviewMediaRoot.appendingPathComponent(goal.id))

        let oldDirectory: URL?
        if let current = goal.ledgerDirectory, !current.isEmpty {
            let candidate = URL(fileURLWithPath: current).standardizedFileURL
            if Self.pathKind(candidate) == .symlink {
                throw YmuxError.message("Archive directories must not be symbolic links")
            }
            if candidate.lastPathComponent == "goals",
               candidate.deletingLastPathComponent().lastPathComponent == "_ymux",
               Self.pathKind(candidate.deletingLastPathComponent()) == .symlink {
                throw YmuxError.message("Archive directories must not be symbolic links")
            }
            oldDirectory = candidate
        } else {
            oldDirectory = nil
        }

        var createdFiles: [URL] = []
        var createdDirectories: [URL] = []
        var replacedMarkdownBackup: Data?
        var oldAssetNamespaces: [String] = []
        var hadOldMarkdown = false
        var hadOldReviewMedia = false

        func ensureDirectory(_ directory: URL) throws {
            // Walk only from `<project>/_ymux` downward so system aliases like `/var` are never flagged.
            var chain: [URL] = []
            var cursor = directory.standardizedFileURL
            let stop = ymuxDir.deletingLastPathComponent().standardizedFileURL.path
            while cursor.path != stop && cursor.path != "/" {
                chain.append(cursor)
                cursor.deleteLastPathComponent()
            }
            for part in chain.reversed() {
                switch Self.pathKind(part) {
                case .directory:
                    continue
                case .missing:
                    try FileManager.default.createDirectory(at: part, withIntermediateDirectories: false)
                    createdDirectories.append(part)
                case .symlink:
                    throw YmuxError.message("Archive directories must not be symbolic links")
                case .file, .other:
                    throw YmuxError.message("Archive directory path is not a directory")
                }
            }
        }

        func copyDirectoryTree(from source: URL, to target: URL) throws {
            let fm = FileManager.default
            guard let items = fm.enumerator(atPath: source.path) else {
                throw YmuxError.message("Cannot read goal archive attachments")
            }
            var relativePaths: [String] = []
            for case let relative as String in items { relativePaths.append(relative) }
            relativePaths.sort()
            for relative in relativePaths {
                let src = source.appendingPathComponent(relative)
                let dst = target.appendingPathComponent(relative)
                switch Self.pathKind(src) {
                case .symlink:
                    throw YmuxError.message("Archive attachments must not contain symbolic links")
                case .directory:
                    try ensureDirectory(dst)
                case .file:
                    try ensureDirectory(dst.deletingLastPathComponent())
                    switch Self.pathKind(dst) {
                    case .missing:
                        try fm.copyItem(at: src, to: dst)
                        createdFiles.append(dst)
                    case .file:
                        guard fm.contentsEqual(atPath: src.path, andPath: dst.path) else {
                            throw YmuxError.message("A different file already exists at the ledger destination")
                        }
                    case .symlink:
                        throw YmuxError.message("Archive attachments must not contain symbolic links")
                    case .directory, .other:
                        throw YmuxError.message("A different file already exists at the ledger destination")
                    }
                case .missing:
                    continue
                case .other:
                    throw YmuxError.message("Invalid file in goal archive attachments")
                }
            }
        }

        do {
            if let oldDirectory, Self.pathKind(oldDirectory) == .directory {
                let sourceMarkdown = oldDirectory.appendingPathComponent(goal.id + ".md")
                switch Self.pathKind(sourceMarkdown) {
                case .missing:
                    break
                case .symlink:
                    throw YmuxError.message("Ledger path is a symbolic link")
                case .file:
                    let data = try Data(contentsOf: sourceMarkdown)
                    if let text = String(data: data, encoding: .utf8), text.hasPrefix(marker) {
                        try ensureDirectory(destination)
                        if existingDestinationMarkdown == nil {
                            try data.write(to: destinationMarkdown, options: .atomic)
                            createdFiles.append(destinationMarkdown)
                        } else if existingDestinationMarkdown != data {
                            replacedMarkdownBackup = existingDestinationMarkdown
                            try data.write(to: destinationMarkdown, options: .atomic)
                        }
                        hadOldMarkdown = true
                    }
                case .directory, .other:
                    break
                }

                let oldAssetsRoot = oldDirectory.appendingPathComponent("assets")
                switch Self.pathKind(oldAssetsRoot) {
                case .symlink:
                    throw YmuxError.message("Archive directories must not be symbolic links")
                case .directory:
                    for ns in Self.assetNamespaces(for: goal, draftText: ledgerDrafts[goal.id]?.text) {
                        let sourceNS = oldAssetsRoot.appendingPathComponent(ns)
                        let destNS = newAssetsRoot.appendingPathComponent(ns)
                        try Self.validateTargetDirectory(destNS)
                        switch Self.pathKind(sourceNS) {
                        case .missing:
                            continue
                        case .symlink:
                            throw YmuxError.message("Archive directories must not be symbolic links")
                        case .directory:
                            try copyDirectoryTree(from: sourceNS, to: destNS)
                            oldAssetNamespaces.append(ns)
                        case .file, .other:
                            throw YmuxError.message("Invalid ledger attachment directory")
                        }
                    }
                case .missing, .file, .other:
                    break
                }

                let oldReviewMediaRoot = oldDirectory.appendingPathComponent("review-media")
                switch Self.pathKind(oldReviewMediaRoot) {
                case .symlink:
                    throw YmuxError.message("Archive directories must not be symbolic links")
                case .directory:
                    let sourceMedia = oldReviewMediaRoot.appendingPathComponent(goal.id)
                    let destMedia = newReviewMediaRoot.appendingPathComponent(goal.id)
                    switch Self.pathKind(sourceMedia) {
                    case .missing:
                        break
                    case .symlink:
                        throw YmuxError.message("Archive directories must not be symbolic links")
                    case .directory:
                        try copyDirectoryTree(from: sourceMedia, to: destMedia)
                        hadOldReviewMedia = true
                    case .file, .other:
                        throw YmuxError.message("Invalid review media directory")
                    }
                case .missing, .file, .other:
                    break
                }
            }
        } catch {
            let partial = StagedLedgerMove(
                goalID: goal.id, oldDirectory: oldDirectory, newDirectory: destination,
                previousLedgerDirectory: goal.ledgerDirectory, oldAssetNamespaces: oldAssetNamespaces,
                hadOldMarkdown: hadOldMarkdown, hadOldReviewMedia: hadOldReviewMedia,
                createdFiles: createdFiles, createdDirectories: createdDirectories,
                replacedMarkdownBackup: replacedMarkdownBackup
            )
            rollbackLedgerMove(partial)
            throw error
        }

        let previous = goal.ledgerDirectory
        goal.ledgerDirectory = destination.path
        return StagedLedgerMove(
            goalID: goal.id, oldDirectory: oldDirectory, newDirectory: destination,
            previousLedgerDirectory: previous, oldAssetNamespaces: oldAssetNamespaces,
            hadOldMarkdown: hadOldMarkdown, hadOldReviewMedia: hadOldReviewMedia,
            createdFiles: createdFiles, createdDirectories: createdDirectories,
            replacedMarkdownBackup: replacedMarkdownBackup
        )
    }

    nonisolated private static func validateTargetDirectory(_ url: URL) throws {
        switch pathKind(url) {
        case .missing, .directory:
            return
        case .symlink:
            throw YmuxError.message("Archive directories must not be symbolic links")
        case .file, .other:
            throw YmuxError.message("Archive directory path is not a directory")
        }
    }

    func rollbackLedgerMove(_ staged: StagedLedgerMove) {
        let fm = FileManager.default
        for file in staged.createdFiles.reversed() where Self.pathKind(file) == .file {
            try? fm.removeItem(at: file)
        }
        if let backup = staged.replacedMarkdownBackup {
            let markdown = staged.newDirectory.appendingPathComponent(staged.goalID + ".md")
            if Self.pathKind(markdown) == .file || Self.pathKind(markdown) == .missing {
                try? backup.write(to: markdown, options: .atomic)
            }
        }
        for directory in staged.createdDirectories.reversed() where Self.pathKind(directory) == .directory {
            if (try? fm.contentsOfDirectory(atPath: directory.path))?.isEmpty == true {
                try? fm.removeItem(at: directory)
            }
        }
    }

    func commitLedgerMove(_ staged: StagedLedgerMove) {
        flushLedgerExports()
        exportGoalLedgers(changedOnly: false, goalID: staged.goalID)
        if ledgerExportErrors[staged.goalID] == nil {
            cleanupOldLedgerFiles(staged)
        }
    }

    private func cleanupOldLedgerFiles(_ staged: StagedLedgerMove) {
        guard let oldDirectory = staged.oldDirectory,
              Self.canonicalLedgerPath(oldDirectory.path) != Self.canonicalLedgerPath(staged.newDirectory.path),
              Self.pathKind(oldDirectory) == .directory else { return }
        let fm = FileManager.default
        if staged.hadOldMarkdown {
            let oldMarkdown = oldDirectory.appendingPathComponent(staged.goalID + ".md")
            if Self.pathKind(oldMarkdown) == .file,
               let text = try? String(contentsOf: oldMarkdown, encoding: .utf8),
               text.hasPrefix(Self.ledgerMarker(for: staged.goalID)) {
                try? fm.removeItem(at: oldMarkdown)
            }
        }
        if !staged.oldAssetNamespaces.isEmpty {
            let oldAssetsRoot = oldDirectory.appendingPathComponent("assets")
            if Self.pathKind(oldAssetsRoot) == .directory {
                for ns in staged.oldAssetNamespaces where ns == staged.goalID || !otherGoalsReferenceAssetNamespace(ns, excluding: staged.goalID) {
                    let oldNS = oldAssetsRoot.appendingPathComponent(ns)
                    if Self.pathKind(oldNS) == .directory { try? fm.removeItem(at: oldNS) }
                }
                if (try? fm.contentsOfDirectory(atPath: oldAssetsRoot.path))?.isEmpty == true {
                    try? fm.removeItem(at: oldAssetsRoot)
                }
            }
        }
        if staged.hadOldReviewMedia {
            let oldMediaRoot = oldDirectory.appendingPathComponent("review-media")
            if Self.pathKind(oldMediaRoot) == .directory {
                let oldMediaGoal = oldMediaRoot.appendingPathComponent(staged.goalID)
                if Self.pathKind(oldMediaGoal) == .directory { try? fm.removeItem(at: oldMediaGoal) }
                if (try? fm.contentsOfDirectory(atPath: oldMediaRoot.path))?.isEmpty == true {
                    try? fm.removeItem(at: oldMediaRoot)
                }
            }
        }
    }

    /// Startup migration (#523): moves locally owned goals (active, snoozed or done) whose ledger
    /// remained in `<data>/goal-ledgers` despite already having a valid primary project directory.
    /// Zero disk writes when nothing qualifies; per-goal failures stay non-blocking.
    func migrateFallbackGoalLedgers() {
        guard let goals = state.goals, !goals.isEmpty else { return }
        let fallback = Self.canonicalLedgerPath(Self.fallbackLedgerDirectory(in: directory).path)
        var candidates: [(index: Int, destination: URL)] = []
        for (index, goal) in goals.enumerated() {
            guard Self.hostOwnsLedger(goal), UUID(uuidString: goal.id) != nil,
                  let current = goal.ledgerDirectory, Self.canonicalLedgerPath(current) == fallback,
                  let destination = Self.primaryProjectLedgerDirectory(for: goal),
                  Self.canonicalLedgerPath(destination.path) != fallback else { continue }
            candidates.append((index, destination))
        }
        guard !candidates.isEmpty else { return }

        var stagedMoves: [StagedLedgerMove] = []
        var migrationErrors: [String: String] = [:]
        for candidate in candidates {
            guard var goal = state.goals?[candidate.index] else { continue }
            do {
                if let staged = try stageLedgerMove(for: &goal, to: candidate.destination, flushPendingExports: false) {
                    state.goals?[candidate.index] = goal
                    stagedMoves.append(staged)
                }
            } catch {
                migrationErrors[goal.id] = "Could not move goal archive to \(candidate.destination.path): \(error.localizedDescription)"
            }
        }
        if !stagedMoves.isEmpty {
            for staged in stagedMoves { resetLedgerExportState(for: staged.goalID) }
            do {
                try persist("goal.ledgers_migrated")
            } catch {
                for staged in stagedMoves {
                    if let idx = state.goals?.firstIndex(where: { $0.id == staged.goalID }) {
                        state.goals?[idx].ledgerDirectory = staged.previousLedgerDirectory
                    }
                    rollbackLedgerMove(staged)
                    migrationErrors[staged.goalID] = "Could not save migrated goal archive location: \(error.localizedDescription)"
                }
                for (goalID, message) in migrationErrors {
                    ledgerExportErrors[goalID] = message
                }
                return
            }
            flushLedgerExports()
            for staged in stagedMoves {
                exportGoalLedgers(changedOnly: false, goalID: staged.goalID)
                if ledgerExportErrors[staged.goalID] == nil {
                    cleanupOldLedgerFiles(staged)
                }
            }
        }
        for (goalID, message) in migrationErrors {
            ledgerExportErrors[goalID] = message
            if let entries = state.goals?.first(where: { $0.id == goalID })?.ledgerEntries {
                ledgerExported[goalID] = entries
            }
        }
    }
}
