import Foundation
import YmuxProtocol

/// A remote goal's inline apps (#356): the snapshot is mirrored like the discussion's other
/// files (`fetchAttachment`), and the state is read and saved on the host that owns the goal.
/// Quick chat posts use the same bridge and fetch their own snapshots.
extension RemoteHost: InlineAppHost {
    public var supportsInlineApps: Bool { hello?.supports(.inlineApps) == true }
    private func goalApp(_ ref: InlineApp.Ref) throws -> HostAPI.AppRef {
        guard ref.surface != .manager else { throw InlineAppError("Only a goal's apps are on \(config.name)") }
        guard supportsInlineApps, ref.artifactID == nil || hello?.supports(.artifactsApps) == true else { throw InlineAppError("Update ymuxd on \(config.name) to use this app") }
        guard link == .connected else { throw InlineAppError("\(config.name) is offline") }
        return HostAPI.AppRef(ref)
    }
    public func inlineAppSnapshot(_ ref: InlineApp.Ref, snapshot: String) async throws -> Data {
        _ = try goalApp(ref)
        if ref.surface == .quickChat {
            if InlineApp.isSnapshotPath(snapshot), let directory = discussionAttachmentDirectory(.quickChat),
               let url = LedgerMarkdown.attachmentURL(snapshot), let file = LedgerMarkdown.attachmentFile(url, directory: directory) {
                return try Data(contentsOf: file)
            }
            guard let chat = view.quickChats.first(where: { view.discussionForQuickChat($0.id)?.entries.contains { $0.id == ref.entryID } == true }) else {
                throw InlineAppError("This app is no longer in the discussion")
            }
            return try await client.managerAttachment(path: snapshot, conversationID: chat.id, quick: true)
        }
        guard InlineApp.isSnapshotPath(snapshot), let directory = filesDirectory, await fetchAttachment(goalID: ref.surface.goalID, path: snapshot),
              let url = LedgerMarkdown.attachmentURL(snapshot), let file = LedgerMarkdown.attachmentFile(url, directory: directory) else {
            throw InlineAppError("Couldn't download this app from \(config.name)")
        }
        return try Data(contentsOf: file)
    }
    public func inlineAppState(_ ref: InlineApp.Ref) async throws -> String? { try await client.appState(goalApp(ref)).state }
    public func setInlineAppState(_ ref: InlineApp.Ref, snapshot: String, state: String?) async throws { try await client.setAppState(goalApp(ref), snapshot: snapshot, state: state) }
    public func reloadInlineApp(_ ref: InlineApp.Ref) async throws { try await client.reloadApp(goalApp(ref)) }
}
