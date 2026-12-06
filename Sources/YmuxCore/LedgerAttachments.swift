import Foundation

/// Stores attachments next to a goal ledger or new-goal draft, under `assets/<namespace>/`.
/// Reading them is the app's: YmuxMac's `LedgerAttachments` extension reads the pasteboard,
/// decides which files are images and converts images to PNG, then passes the bytes here.
public enum LedgerAttachments {
    private static func validateNamespace(_ id: String) throws {
        guard UUID(uuidString: id) != nil else { throw YmuxError.message("Invalid attachment identifier") }
    }
    private static func createLedgerDirectory(_ directory: URL) throws {
        for url in [directory, directory.deletingLastPathComponent()] {
            guard !((try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false) else { throw YmuxError.message("Archive directories must not be symbolic links") }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Stores `data` as a file link named after `filename` (its last path component) and returns its Markdown.
    public static func storeFile(_ data: Data, named filename: String, directory: URL, namespace id: String) throws -> String {
        try validateNamespace(id)
        // Safe basename keeps the archive link portable and Markdown unambiguous.
        let name = String(filename.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) ? String($0) : "_" }.joined().prefix(160))
        let relative = "assets/" + id + "/" + UUID().uuidString + "/" + (name.isEmpty ? "attachment" : name)
        let file = directory.appendingPathComponent(relative)
        try createLedgerDirectory(directory)
        try createLedgerDirectory(directory.appendingPathComponent("assets/" + id))
        try createLedgerDirectory(file.deletingLastPathComponent())
        try data.write(to: file, options: .atomic)
        return "[" + (name.isEmpty ? "Attachment" : name) + "](\(relative))"
    }

    /// Checks that `data` is a PNG within the Mac importer's limits (16 MB, 12,000 pixels
    /// per side, 32 megapixels), from its header alone, so it works without an image
    /// decoder (on Linux, for ymuxd). The host API stores a client's images with it.
    public static func checkPNG(_ data: Data) throws {
        let bytes = [UInt8](data.prefix(24))
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        func number(_ at: Int) -> Int { bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        guard data.count <= 16 * 1024 * 1024, bytes.count == 24, Array(bytes[0..<8]) == signature, Array(bytes[12..<16]) == Array("IHDR".utf8) else {
            throw YmuxError.message("Attach a PNG image up to 16 MB")
        }
        let width = number(16), height = number(20)
        guard width > 0, height > 0, width <= 12000, height <= 12000, width * height <= 32_000_000 else { throw YmuxError.message("Choose an image up to 12,000 pixels per side") }
    }

    /// Stores PNG bytes the caller has already checked and converted, and returns their Markdown image.
    public static func storePNG(_ png: Data, directory: URL, namespace id: String) throws -> String {
        try validateNamespace(id)
        let relative = "assets/" + id + "/" + UUID().uuidString + ".png"
        let file = directory.appendingPathComponent(relative)
        try createLedgerDirectory(directory)
        try createLedgerDirectory(file.deletingLastPathComponent())
        try png.write(to: file, options: .atomic)
        return "![Image](\(relative))"
    }
}
