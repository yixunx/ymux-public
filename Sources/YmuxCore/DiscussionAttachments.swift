import Foundation
import YmuxProtocol

/// The goal manager's and quick chat's discussions (#280, #303), which take pasted and
/// attached files as a goal's discussion does (#325). They have no discussion archive, so
/// their files are kept in the data folder, one folder for each:
/// `<data>/discussion-attachments/<kind>/assets/<namespace>/…`, with a new namespace for
/// each paste. Entries link them as `assets/…`, as a goal's do, so the Mac's page and the
/// phone show them the same way, and the agent gets each file's absolute path with the
/// message (`withAttachmentPaths`).
///
/// The files stay when the discussion is cleared: the conversation moves to Past Sessions
/// (#479), and deleting it there removes them. Files pasted into a box and never sent stay.
public enum SessionDiscussionKind: String, Codable, Sendable, CaseIterable {
    case goalManager = "goal-manager", quickChat = "quick-chat"
}

@MainActor extension Coordinator {
    /// The folder `kind`'s attachments are under (not created until something is stored).
    public func discussionAttachmentDirectory(_ kind: SessionDiscussionKind) -> URL? {
        directory.resolvingSymlinksInPath().appendingPathComponent("discussion-attachments").appendingPathComponent(kind.rawValue)
    }
    /// The kind of `sessionID`'s discussion: the top goal manager's or the current quick chat's.
    func discussionKind(_ sessionID: String) -> SessionDiscussionKind? {
        if view.goalManager(sessionID) != nil { return .goalManager }
        if view.quickChat?.id == sessionID { return .quickChat }
        return nil
    }
    /// What the session's agent gets for the user's message: the text, and when it links
    /// files from its discussion folder, their absolute paths.
    func discussionDelivery(_ sessionID: String, text: String) -> String {
        Self.withAttachmentPaths(text, directory: discussionKind(sessionID).flatMap(discussionAttachmentDirectory))
    }
    /// Removes the files in the discussion folder `directory` that `entries` link, except `kept`
    /// ones, and the folders that leaves empty. Only files inside its `assets` folder are touched.
    nonisolated static func removeDiscussionFiles(_ entries: [GoalLedgerEntry], directory: URL, keeping kept: Set<String>) {
        let assets = directory.appendingPathComponent("assets").standardizedFileURL
        for entry in entries {
            let apps = InlineApp.snapshots(in: entry.body)
            InlineAppFiles.removeAll(in: entry.body, directory: directory, keeping: Set(apps.filter { InlineAppFiles.file($0, directory: directory).map { kept.contains($0.path) } ?? true }))
            for file in LedgerMarkdown.attachmentPaths(in: entry.body, directory: directory) where !kept.contains(file.path) {
                var url = URL(fileURLWithPath: file.path)
                guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
                url.deleteLastPathComponent()
                while url.standardizedFileURL.path.hasPrefix(assets.path + "/"),
                      (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty == true {
                    try? FileManager.default.removeItem(at: url)
                    url.deleteLastPathComponent()
                }
            }
        }
    }
}

extension Coordinator {
    /// `text` with the note the lead gets for review comments (`attachmentNote`) appended
    /// when it links files in `directory`'s `assets` folder: each one's absolute path, so an
    /// agent outside a goal's discussion (the goal manager, quick chat, an agent messaged
    /// directly) can read them with its own tools (#325). Unchanged without such links.
    public nonisolated static func withAttachmentPaths(_ text: String, directory: URL?) -> String {
        guard let note = attachmentNote([text], directory: directory) else { return text }
        return text + "\n\n" + note
    }
}
