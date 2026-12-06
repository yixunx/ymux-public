import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import YmuxCore

/// Reading attachments on macOS: the pasteboard, file types and image decoding.
/// Core's `LedgerAttachments` stores what these pass it.
public extension LedgerAttachments {
    private static var maximumFileBytes: Int { 16 * 1024 * 1024 }

    /// nil means ordinary text paste. File URLs can yield attachment links or local paths.
    /// `directory` is worked out only for files and pictures: a goal's folder makes sure
    /// its discussion archive is written, which a text paste mustn't wait for (#432).
    static func pasteboard(_ pasteboard: NSPasteboard, directory: @autoclosure () throws -> URL, namespace id: String) throws -> String? {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            guard files.count <= 20 else { throw YmuxError.message("Paste up to 20 files at a time") }
            let directory = try directory()
            return try files.map { try file($0, directory: directory, namespace: id) }.joined(separator: "\n\n")
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type) { return try image(data, directory: directory(), namespace: id) }
        }
        return nil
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
    func importGoalLedgerPasteboard(_ id: String, pasteboard: NSPasteboard) throws -> String? {
        try LedgerAttachments.pasteboard(pasteboard, directory: goalLedgerAttachmentDirectory(id), namespace: id)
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
    func importDiscussionPasteboard(_ kind: SessionDiscussionKind, pasteboard: NSPasteboard) throws -> String? {
        try LedgerAttachments.pasteboard(pasteboard, directory: discussionDirectory(kind), namespace: UUID().uuidString)
    }
    func importDiscussionFile(_ kind: SessionDiscussionKind, url: URL) throws -> String {
        try LedgerAttachments.file(url, directory: discussionDirectory(kind), namespace: UUID().uuidString)
    }
}
