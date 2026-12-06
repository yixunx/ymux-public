import Foundation

/// The goal manager's and quick chat's discussions (#280, #303), which take pasted and
/// attached files as a goal's discussion does (#325). They have no discussion archive, so
/// their files are kept in the data folder, one folder for each:
/// `<data>/discussion-attachments/<kind>/assets/<namespace>/…`, with a new namespace for
/// each paste. Entries link them as `assets/…`, as a goal's do, so the Mac's page and the
/// phone show them the same way, and the agent gets each file's absolute path with the
/// message (`withAttachmentPaths`).
///
/// Clearing the discussion (Clear, or `/clear` in its terminal) removes the files its
/// entries linked. Files pasted into a box and never sent stay, as do those of a
/// discussion that ended because the goal manager or quick chat's project changed.
public enum SessionDiscussionKind: String, Sendable, CaseIterable {
    case goalManager = "goal-manager", quickChat = "quick-chat"
}

@MainActor extension Coordinator {
    /// The folder `kind`'s attachments are under (not created until something is stored).
    public func discussionAttachmentDirectory(_ kind: SessionDiscussionKind) -> URL? {
        directory.resolvingSymlinksInPath().appendingPathComponent("discussion-attachments").appendingPathComponent(kind.rawValue)
    }
    /// The kind of `sessionID`'s discussion: the top goal manager's or the current quick chat's.
    func discussionKind(_ sessionID: String) -> SessionDiscussionKind? {
        if topManager?.id == sessionID { return .goalManager }
        if view.quickChat?.id == sessionID { return .quickChat }
        return nil
    }
    /// What the session's agent gets for the user's message: the text, and when it links
    /// files from its discussion folder, their absolute paths.
    func discussionDelivery(_ sessionID: String, text: String) -> String {
        Self.withAttachmentPaths(text, directory: discussionKind(sessionID).flatMap(discussionAttachmentDirectory))
    }
    /// Removes the files `entries` link from `sessionID`'s discussion folder, and the
    /// folders that leaves empty. Only files inside its `assets` folder are touched.
    func removeDiscussionAttachments(_ sessionID: String, entries: [GoalLedgerEntry]) {
        guard let kind = discussionKind(sessionID), let directory = discussionAttachmentDirectory(kind) else { return }
        let assets = directory.appendingPathComponent("assets").standardizedFileURL
        for entry in entries where entry.authorID != "human" { InlineAppFiles.removeAll(in: entry.body, directory: directory) }
        for file in entries.flatMap({ LedgerMarkdown.attachmentPaths(in: $0.body, directory: directory) }) {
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
