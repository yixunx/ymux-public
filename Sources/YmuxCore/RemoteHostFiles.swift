import Foundation
import YmuxProtocol

/// A remote host's files on this Mac (step 6c): a mirror folder beside its cache file.
///
/// - Discussion images: the page asks for `assets/<goalID>/…` under `goalLedgerURL`'s
///   folder, as for a local goal. A file not mirrored yet is fetched with `goal.attachment`
///   when the page first shows it (`fetchAttachment`).
/// - Imported files and images: the Mac's importers write them to the same folder
///   (`goalLedgerAttachmentDirectory`) and put a link in the reply. Sending the reply takes
///   the attachments the host doesn't have out of the text and sends them as `attachments`;
///   the host stores them and links them at the end of the reply.
/// - File artifacts: fetched into `artifacts/` with `goal.attachment`'s `artifact` and
///   opened from there, read-only (`fetchArtifact`).
/// - Goal file links: fetched on every click into `linked-files/` (`fetchLinkedFile`).
extension RemoteHost {
    /// Nil without a cache folder (tests).
    public var filesDirectory: URL? { cacheDirectory?.appendingPathComponent("\(config.id)-files", isDirectory: true) }

    /// Fetches a discussion image into the mirror if it isn't there; false if it can't be.
    public func fetchAttachment(goalID: String, path: String) async -> Bool {
        guard let directory = filesDirectory, let url = LedgerMarkdown.attachmentURL(path),
              let file = LedgerMarkdown.attachmentFile(url, directory: directory) ?? Self.mirrorFile(path, in: directory) else { return false }
        if FileManager.default.fileExists(atPath: file.path) { return true }
        guard link == .connected, hello?.supports(.goalAttachment) == true else { return false }
        do {
            let data = try await client.attachment(goalID: goalID, path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return true
        } catch { return false }
    }
    /// Where an `assets/<goal>/<name>` link's file goes in the mirror before it exists
    /// (`attachmentFile` answers only for files that are there).
    static func mirrorFile(_ path: String, in directory: URL) -> URL? {
        let parts = path.split(separator: "/").map(String.init)
        guard (3...4).contains(parts.count), parts[0] == "assets", !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\\") || $0.contains("%") }) else { return nil }
        let file = parts.reduce(directory) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard file == file.resolvingSymlinksInPath() else { return nil }
        return file
    }

    /// Fetches a goal's file artifact and returns the local copy, read-only. Fetched again
    /// each time, so it's the host's current file.
    public func fetchArtifact(goalID: String, artifact: GoalArtifact) async throws -> URL {
        guard let directory = filesDirectory else { throw YmuxError.message("No folder for \(config.name)'s files") }
        guard link == .connected else { throw YmuxError.message("\(config.name) is offline") }
        guard hello?.supports(.artifactFiles) == true else { throw YmuxError.message("Update ymuxd on \(config.name) to open its files (Settings → Remote Hosts)") }
        guard let source = artifact.destination, source.isFileURL else { throw YmuxError.message("Not a file") }
        let data = try await client.artifactFile(goalID: goalID, artifact: artifact.url, path: source.path)
        let folder = directory.appendingPathComponent("artifacts").appendingPathComponent(goalID)
            .appendingPathComponent(String(PortableSHA256.hash(data: Data(artifact.url.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(source.lastPathComponent.isEmpty ? "file" : source.lastPathComponent)
        if FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try FileManager.default.removeItem(at: file)
        }
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        return file
    }

    /// Fetch the current contents of an absolute path linked by this goal.
    public func fetchLinkedFile(goalID: String, path: String) async throws -> URL {
        guard link == .connected else { throw YmuxError.message("The host is offline.") }
        guard hello?.supports(.linkedFiles) == true else {
            throw YmuxError.message("Update ymuxd to open file links from this host.")
        }
        let unavailable = YmuxError.message("The file is unavailable. It may be missing, a folder, or a path the host refuses.")
        guard let directory = filesDirectory else { throw YmuxError.message("The host’s local mirror folder is unavailable.") }
        // Send the authored spelling; validate and normalize it on the host.
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw unavailable }
        var target = URLComponents()
        target.scheme = "file"; target.host = ""; target.path = path
        guard let url = target.url else { throw unavailable }
        let data: Data
        do {
            data = try await client.linkedFile(goalID: goalID, url: url)
        } catch let failure as HostAPI.Failure where failure.code == HostAPI.ErrorCode.notFound.rawValue {
            throw unavailable
        } catch {
            guard link == .connected else { throw YmuxError.message("The host is offline.") }
            throw error
        }
        let key = PortableSHA256.hash(data: Data((goalID + "\u{0}" + path).utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = directory.appendingPathComponent("linked-files").appendingPathComponent(key)
        let file = folder.appendingPathComponent((path as NSString).lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        return file
    }

    /// Upload newly imported attachments; already-published host links remain references.
    /// Validate before queueing, so a refusal leaves the editor and draft intact.
    func replyAttachments(_ goalID: String, text: String, quick: Bool = false) throws -> (text: String, attachments: [HostAPI.Attachment]?) {
        let goal = view.state.goals?.first { $0.id == goalID }
        let entries = quick ? view.discussionForQuickChat(goalID)?.entries : goal?.ledgerEntries
        let known = Set(([goal?.detail ?? ""] + (entries ?? []).map(\.body)).flatMap(LedgerMarkdown.attachmentTargets))
        let targets = LedgerMarkdown.attachmentTargets(in: text).filter { (quick || $0.hasPrefix("assets/\(goalID)/")) && !known.contains($0) }
        guard !targets.isEmpty else { return (text, nil) }
        guard hello?.supports(.attachments) == true else { throw YmuxError.message("\(config.name) doesn't support attachments. Update ymuxd or remove the attachment links. Your reply hasn't been sent.") }
        guard targets.count <= HostAPI.Attachment.maximumCount else { throw YmuxError.message("A reply can carry up to \(HostAPI.Attachment.maximumCount) files") }
        var remaining = text, attachments: [HostAPI.Attachment] = [], total = 0
        for target in targets {
            guard let directory = quick ? discussionAttachmentDirectory(.quickChat) : filesDirectory, let url = LedgerMarkdown.attachmentURL(target), let file = LedgerMarkdown.attachmentFile(url, directory: directory),
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw YmuxError.message("An attached file is missing or unreadable. Reattach it or remove its link. Your reply hasn't been sent.") }
            // PNG imports have three path components; named file imports have four (#325).
            let isImage = target.split(separator: "/").count == 3 && file.pathExtension.lowercased() == "png"
            guard isImage || hello?.supports(.fileAttachments) == true else { throw YmuxError.message("\(config.name) accepts only PNG images. Update ymuxd to send files, or remove the file links. Your reply hasn't been sent.") }
            guard size <= HostAPI.Attachment.maximumTotalBytes - total else { throw YmuxError.message("A reply's attachments can be up to 11 MB in all") }
            let data = try Data(contentsOf: file)
            guard data.count <= HostAPI.Attachment.maximumTotalBytes - total else { throw YmuxError.message("A reply's attachments can be up to 11 MB in all") }
            total += data.count
            if isImage { try LedgerAttachments.checkPNG(data) }
            attachments.append(HostAPI.Attachment(type: isImage ? HostAPI.Attachment.png : "application/octet-stream", data: data, filename: isImage ? nil : file.lastPathComponent))
            remaining = Self.removingAttachmentLinks(to: target, in: remaining)
        }
        return (remaining.trimmingCharacters(in: .whitespacesAndNewlines), attachments)
    }
    static func removingAttachmentLinks(to target: String, in text: String) -> String {
        let pattern = "!?\\[[^\\]]*\\]\\(<?" + NSRegularExpression.escapedPattern(for: target) + ">?\\)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }
}
