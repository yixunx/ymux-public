import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import YmuxCore

/// The text a paste would replace in a reply. AppKit and WebKit both report
/// UTF-16 offsets, but the send limit counts Swift Characters.
public struct ReplyPaste {
    public static let limit = 32_000
    public static let attachmentThreshold = 8_000
    private let draft: String
    private let selection: NSRange
    fileprivate let asText: Bool
    private let markdown: () -> String?

    public init(draft: String = "", selection: NSRange = NSRange(), asText: Bool = false, markdown: @escaping () -> String? = { nil }) {
        self.draft = draft; self.selection = selection; self.asText = asText; self.markdown = markdown
    }

    fileprivate func fits(_ insertion: String) -> Bool {
        let original = draft as NSString
        guard selection.location >= 0, selection.location <= original.length,
              selection.length >= 0, selection.length <= original.length - selection.location else { return false }
        return original.replacingCharacters(in: selection, with: insertion).count <= Self.limit
    }

    fileprivate func shouldAttach(_ text: String) -> Bool {
        // Stop counting early on large logs and don't parse their HTML. For
        // shorter copies include any link destinations restored by the editor.
        return text.index(text.startIndex, offsetBy: Self.attachmentThreshold, limitedBy: text.endIndex) != nil || !fits(markdown() ?? text)
    }
}

/// Reading attachments on macOS: the pasteboard, file types and image decoding.
/// Core's `LedgerAttachments` stores what these pass it.
public extension LedgerAttachments {
    private static var maximumFileBytes: Int { 16 * 1024 * 1024 }

    /// nil means ordinary text paste. File URLs can yield attachment links or local paths.
    /// Resolve the directory only for actual imports: a goal's folder makes sure
    /// its discussion archive is written, which a text paste mustn't wait for (#432).
    static func pasteboard(_ pasteboard: NSPasteboard, directory: @autoclosure () throws -> URL, namespace id: String, reply: ReplyPaste? = nil) throws -> String? {
        // Paste as Text takes only the string, even if there's also a file or image.
        if let reply, reply.asText {
            if let text = pasteboard.string(forType: .string), !reply.fits(text) {
                throw YmuxError.message("Too long to paste as text. Use Paste to attach it.")
            }
            return nil
        }
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            guard files.count <= 20 else { throw YmuxError.message("Paste up to 20 files at a time") }
            let directory = try directory()
            return try files.map { try file($0, directory: directory, namespace: id) }.joined(separator: "\n\n")
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type) { return try image(data, directory: directory(), namespace: id) }
        }
        guard let reply, let text = pasteboard.string(forType: .string), reply.shouldAttach(text) else { return nil }
        guard text.utf8.count <= maximumFileBytes else { throw YmuxError.message("Paste up to 16 MB of text at a time.") }
        // storeFile uses a fresh UUID under the namespace. Include the newline
        // the editors add, and refuse before creating a file if even that won't fit.
        let name = "Pasted.txt"
        guard reply.fits("[\(name)](assets/\(id)/\(UUID().uuidString)/\(name))\n") else {
            throw YmuxError.message("Shorten the draft to make room for the attachment.")
        }
        return try storeFile(Data(text.utf8), named: name, directory: directory(), namespace: id)
    }

    static func file(_ url: URL, directory: URL, namespace id: String) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
        guard url.isFileURL, values.isRegularFile == true else { throw YmuxError.message("Attach regular files, not folders") }
        if let size = values.fileSize, size > maximumFileBytes { return pathMarkdown(url.path) }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumFileBytes else { return pathMarkdown(url.path) }
        if values.contentType?.conforms(to: .image) == true { return try image(data, directory: directory, namespace: id) }
        return try storeFile(data, named: url.lastPathComponent, directory: directory, namespace: id)
    }

    /// Keep spaces and Markdown punctuation in the path together as inline code.
    private static func pathMarkdown(_ path: String) -> String {
        let backticks = path.filter { $0 == "`" }.count
        let fence = String(repeating: "`", count: backticks + 1)
        let padding = backticks == 0 ? "" : " "
        return fence + padding + path + padding + fence
    }

    static func image(_ data: Data, directory: URL, namespace id: String) throws -> String {
        guard data.count <= maximumFileBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 12000, height <= 12000, width * height <= 32_000_000,
              let image = NSBitmapImageRep(data: data),
              let png = image.representation(using: .png, properties: [:]) else { throw YmuxError.message("Choose an image up to 16 MB and 12,000 pixels per side") }
        return try storePNG(png, directory: directory, namespace: id)
    }
}

/// Importing into a goal's ledger folder (`goalLedgerAttachmentDirectory`), on any host
/// whose files are local. Step 6: a remote host gets an upload instead.
@MainActor public extension WorkspaceLocalFiles {
    func importGoalLedgerPasteboard(_ id: String, pasteboard: NSPasteboard, reply: ReplyPaste? = ReplyPaste()) throws -> String? {
        try LedgerAttachments.pasteboard(pasteboard, directory: goalLedgerAttachmentDirectory(id), namespace: id, reply: reply)
    }
    func importGoalLedgerFile(_ id: String, url: URL) throws -> String {
        try LedgerAttachments.file(url, directory: goalLedgerAttachmentDirectory(id), namespace: id)
    }
    func importGoalLedgerImage(_ id: String, data: Data) throws -> String {
        try LedgerAttachments.image(data, directory: goalLedgerAttachmentDirectory(id), namespace: id)
    }
}

/// Importing into the goal manager's or quick chat's attachment folder (#325). Each paste or
/// pick gets its own namespace: the discussion has no goal ID to name it after.
@MainActor public extension WorkspaceLocalFiles {
    private func discussionDirectory(_ kind: SessionDiscussionKind) throws -> URL {
        guard let directory = discussionAttachmentDirectory(kind) else { throw YmuxError.message("Attachments aren't available here") }
        return directory
    }
    func importDiscussionPasteboard(_ kind: SessionDiscussionKind, pasteboard: NSPasteboard, reply: ReplyPaste? = ReplyPaste()) throws -> String? {
        try LedgerAttachments.pasteboard(pasteboard, directory: discussionDirectory(kind), namespace: UUID().uuidString, reply: reply)
    }
    func importDiscussionFile(_ kind: SessionDiscussionKind, url: URL) throws -> String {
        try LedgerAttachments.file(url, directory: discussionDirectory(kind), namespace: UUID().uuidString)
    }
}
