import Foundation
import UniformTypeIdentifiers

/// What clicking a local file link does. These links are written by agents, and
/// opening some files runs them (a `.command` or an app), so only documents
/// open directly; anything else is shown in Finder for the user to decide.
public enum LocalFileLink {
    public enum Action: Equatable { case open(URL), openFolder(URL), reveal(URL), missing }
    public static func action(for url: URL) -> Action {
        // A link's name says nothing about what it points at.
        let file = url.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) else { return .missing }
        if isDirectory.boolValue {
            // An app is a directory too. Only browse ordinary folders.
            guard (try? file.resourceValues(forKeys: [.isPackageKey]).isPackage) == false else { return .reveal(file) }
            return .openFolder(file)
        }
        return isDocument(file) ? .open(file) : .reveal(file)
    }
    private static let documents: [UTType] = [.plainText, .html, .json, .commaSeparatedText, .rtf, .pdf, .image, .audiovisualContent]
    private static let runnable: [UTType] = [.sourceCode, .script, .executable, .application, .applicationBundle, .bundle, .package]
    static func isDocument(_ file: URL) -> Bool {
        guard let type = UTType(filenameExtension: file.pathExtension) else { return false }
        return !runnable.contains(where: type.conforms) && documents.contains(where: type.conforms)
    }
}
