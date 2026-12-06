import Foundation

/// Current persisted format. Unversioned data is rejected before decoding.
public enum SnapshotFormat {
    public static let version = 1
    public static let catalogVersion = 1

    public static let bridgeInstruction = "This release requires migrated storage version 1. Use the signed v0.52.0 bridge (https://github.com/yixunx/ymux/releases/tag/v0.52.0) to run completed-work migration, then use v0.53.0 to resume held goals before reopening with this release. No old data was converted."

    public static let unfinishedRecoveryInstruction = "This store still contains goals held after migration. Open it with signed v0.53.0 (https://github.com/yixunx/ymux/releases/tag/v0.53.0), choose Goals → each goal’s ⋯ menu → Resume after migration (parents first), then quit normally and reopen with this release. If v0.53.0 reports incomplete data, use signed v0.52.0 for those same menu actions without rerunning migration. No goals were resumed or rewritten."

    static func validateCurrent(_ state: Snapshot) throws {
        guard state.storageVersion == version else { throw YmuxError.message(bridgeInstruction) }
        guard state.goals != nil, state.supervisorUpdates != nil,
              state.sessions.allSatisfy({ $0.isHistoryOnly || $0.toolCatalogVersion == catalogVersion }),
              (state.goals ?? []).allSatisfy({ $0.projectIDs != nil && $0.workState != nil && $0.automaticOwner != nil && $0.requiresHumanCompletion != nil && $0.ledgerEntries != nil && $0.ledgerDirectory != nil }) else {
            throw YmuxError.message("Incomplete current-format data or unsupported executable tool catalog. " + bridgeInstruction)
        }
    }
}
