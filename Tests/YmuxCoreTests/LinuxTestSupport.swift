#if !os(macOS)
import Foundation
@testable import YmuxCore

// LINUX ONLY.

/// Linux has no Objective-C autorelease pools; tests use them to release a coordinator promptly.
func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result { try body() }

// Stand-ins for YmuxMac's attachment importer, so the tests of what happens
// to attachments (drafts, review comments, delivery to the lead) also run on Linux.
// They store the bytes as given: checking file types and decoding images is YmuxMac's,
// tested on macOS.

enum LinuxTestAttachments {
    /// A 1×1 PNG.
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
}

extension LedgerAttachments {
    static func file(_ url: URL, directory: URL, namespace id: String) throws -> String {
        try storeFile(Data(contentsOf: url), named: url.lastPathComponent, directory: directory, namespace: id)
    }
    static func image(_ data: Data, directory: URL, namespace id: String) throws -> String {
        try storePNG(data, directory: directory, namespace: id)
    }
}

extension Coordinator {
    func importGoalLedgerFile(_ id: String, url: URL) throws -> String {
        try LedgerAttachments.file(url, directory: goalLedgerAttachmentDirectory(id), namespace: id)
    }
    func importGoalLedgerImage(_ id: String, data: Data) throws -> String {
        try LedgerAttachments.image(data, directory: goalLedgerAttachmentDirectory(id), namespace: id)
    }
}
#endif
