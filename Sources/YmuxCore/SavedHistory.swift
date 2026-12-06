import Foundation

/// Immutable archive provenance. Preserve its wire fields when saving current records.
/// These records do not perform migration or schedule work.
public struct CompletedMigration: Codable {
    public var id: String
    public var completedAt: Date
    public var backupPath: String
    public var backupManifestSHA256: String
    public var retiredSessionIDs: [String]
    public var historyFiles: [MigrationFile]
    public var missingNativeHistory: [String]
    public var retiredCoordination: MigrationRetirementCounts?
}
public struct MigrationRetirementCounts: Codable {
    public var disconnectedSessions: Int
    public var messages: Int
    public var goalReviews: Int
    public var humanReplies: Int
    public var unresolvedReceipts: Int?
}

public struct MigrationFile: Codable {
    public var path: String
    public var source: String?
    public var sha256: String
}

@MainActor public extension Coordinator {
    func savedHistoryDirectory(_ id: String) throws -> URL {
        guard let s = state.sessions.first(where: { $0.id == id && $0.isHistoryOnly }),
              let migration = state.migration, migration.retiredSessionIDs.contains(id),
              let path = s.savedHistoryPath else { throw YmuxError.message("No saved history for this session") }
        let expected = directory.resolvingSymlinksInPath().appendingPathComponent("migration-history/\(migration.id)/\(id)")
        guard URL(fileURLWithPath: path).resolvingSymlinksInPath().path == expected.path,
              (try? expected.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))?.isDirectory == true,
              expected.resolvingSymlinksInPath().path == expected.path else { throw YmuxError.message("Saved history is missing or outside the saved archive") }
        return expected
    }
}
