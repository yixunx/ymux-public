import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Pictures and short videos in a guided review's step explanations (#188
/// round 4). The agent writes `![caption](path)` to a local file; when the guide
/// is saved, ymux checks the file by its content, copies it into the goal's own
/// storage under a name made of its SHA-256, and points the Markdown at
/// `ymux-media:<name>`. The page loads only those files, through its own
/// scheme: never a remote URL, and SVG only as an image, never inline.
public enum ReviewMedia {
    public static let scheme = "ymux-media"
    public static let imageLimit = 10 * 1024 * 1024
    public static let videoLimit = 25 * 1024 * 1024
    /// What one version's steps may add in all, and how many files.
    public static let versionLimit = 60 * 1024 * 1024
    public static let countLimit = 20
    static let reference = try! NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^\s)]+)\)"#)
    static let name = try! NSRegularExpression(pattern: #"^[0-9a-f]{64}\.(png|jpg|gif|svg|mp4)$"#)

    /// Whether `text` has a picture or video reference (`![caption](target)`): a field whose
    /// media ymux doesn't copy says so in a warning rather than dropping it unseen (#417).
    public static func hasReference(_ text: String) -> Bool {
        reference.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    /// A stored file's name, as `ymux-media:` links and the page's scheme use it.
    public static func isName(_ text: String) -> Bool {
        name.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    static func storedNames(in text: String) -> [String] {
        let ns = text as NSString
        return reference.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let target = ns.substring(with: match.range(at: 2))
            guard target.hasPrefix(scheme + ":") else { return nil }
            let name = String(target.dropFirst(scheme.count + 1))
            return isName(name) ? name : nil
        }
    }

    /// Removes only regular, content-named files from the app's media directories.
    static func removeUnused(in folder: URL, keeping names: Set<String>, onError: (Error) -> Void) {
        for directory in [folder, folder.deletingLastPathComponent()] {
            let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink == false else { return }
        }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            for file in files where isName(file.lastPathComponent) && !names.contains(file.lastPathComponent) {
                let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink == false else { continue }
                do { try FileManager.default.removeItem(at: file) } catch { onError(error) }
            }
        } catch { onError(error) }
    }

    public static func mimeType(_ name: String) -> String {
        switch (name as NSString).pathExtension {
        case "png": "image/png"
        case "jpg": "image/jpeg"
        case "gif": "image/gif"
        case "svg": "image/svg+xml"
        case "mp4": "video/mp4"
        default: "application/octet-stream"
        }
    }

    /// The file's kind by its content, or nil when it isn't one ymux shows.
    /// APNG is a PNG; SVG must be XML whose root element is `svg`.
    public static func kind(of data: Data) -> String? {
        let bytes = [UInt8](data.prefix(16))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) { return "gif" }
        if bytes.count >= 12, Array(bytes[4..<8]) == Array("ftyp".utf8) { return "mp4" }
        if !data.contains(0), Root.name(of: data) == "svg" { return "svg" }
        return nil
    }
    private final class Root: NSObject, XMLParserDelegate {
        var name: String?
        static func name(of data: Data) -> String? {
            let parser = XMLParser(data: data), root = Root()
            parser.shouldResolveExternalEntities = false
            parser.delegate = root
            _ = parser.parse()
            return root.name
        }
        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            if name == nil { name = element.split(separator: ":").last.map(String.init) }
            parser.abortParsing()
        }
    }

    public struct Stored: Sendable {
        public var texts: [String]
        public var errors: [String]
        /// References ymux leaves as text (#417): a remote picture, for example in a PR
        /// description the agent pasted as it is. The page shows them as text and never loads them.
        public var warnings: [String] = []
    }
    /// Each step's Markdown, labeled "Step n".
    public static func store(_ texts: [String], checkout: String, folder: URL?) -> Stored {
        store(texts.enumerated().map { ("Step \($0.offset + 1)", $0.element) }, checkout: checkout, folder: folder)
    }
    /// Copies the files each text's Markdown references into `folder` and
    /// rewrites the references; `checkout` resolves relative paths. Existing
    /// `ymux-media:` references must name a stored file. Errors and warnings
    /// start with the text's label: a step, or the summary's fields (#417), which
    /// share the version's limits.
    public static func store(_ texts: [(label: String, text: String)], checkout: String, folder: URL?) -> Stored {
        var result = Stored(texts: [], errors: []), budget = versionLimit, count = 0, seen: Set<String> = []
        for (label, text) in texts {
            let ns = text as NSString, output = NSMutableString(string: text)
            for match in reference.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                let target = ns.substring(with: match.range(at: 2))
                if target.hasPrefix(scheme + ":") {
                    // A picture this goal already has: it counts toward the version's limits too (R4-7).
                    let stored = String(target.dropFirst(scheme.count + 1))
                    var info = stat()
                    guard isName(stored), let folder, lstat(folder.appendingPathComponent(stored).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                        result.errors.append("\(label): \(target) isn't a picture ymux has for this goal; reference the file by its path"); continue
                    }
                    if seen.insert(stored).inserted {
                        count += 1; budget -= Int(info.st_size)
                        if count > countLimit || budget < 0 { result.errors.append("\(label): a guide version can show at most \(countLimit) pictures and videos, \(versionLimit / 1024 / 1024) MB in all") }
                    }
                    continue
                }
                if target.contains("://") || target.hasPrefix("data:") {
                    // Not an error (#417): a PR description pasted as it is often has GitHub-hosted pictures.
                    result.warnings.append("\(label): \(target.prefix(80)) isn't loaded: the page shows only local files, so this reference shows as text. To show the picture, save it as a local file and reference its path."); continue
                }
                guard let folder else { result.errors.append("\(label): ymux has nowhere to keep pictures for this goal"); continue }
                let path = target.hasPrefix("/") ? target : (checkout as NSString).appendingPathComponent(target)
                let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true, let size = values.fileSize else {
                    result.errors.append("\(label): \(target) isn't a file ymux can read"); continue
                }
                guard size <= videoLimit, let data = try? Data(contentsOf: url), let kind = kind(of: data) else {
                    result.errors.append("\(label): \(target) isn't a PNG, JPEG, GIF, SVG or MP4 file of at most \(videoLimit / 1024 / 1024) MB"); continue
                }
                if kind != "mp4", size > imageLimit { result.errors.append("\(label): \(target) is over \(imageLimit / 1024 / 1024) MB; pictures are limited to that"); continue }
                let stored = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "." + kind
                if seen.insert(stored).inserted {
                    count += 1; budget -= size
                    guard count <= countLimit, budget >= 0 else {
                        result.errors.append("\(label): a guide version can add at most \(countLimit) pictures and videos, \(versionLimit / 1024 / 1024) MB in all"); continue
                    }
                }
                let destination = folder.appendingPathComponent(stored)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    do {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try data.write(to: destination, options: .atomic)
                    } catch { result.errors.append("\(label): ymux couldn't keep \(target): \(error.localizedDescription)"); continue }
                }
                output.replaceCharacters(in: match.range(at: 2), with: scheme + ":" + stored)
            }
            result.texts.append(output as String)
        }
        return result
    }

    /// The bytes a `Range` header asks for (R4-11): `start-end`, `start-` or the
    /// last `-n`; nil to send the whole file (no header, or one it doesn't follow).
    public static func byteRange(_ header: String?, count: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes="), count > 0 else { return nil }
        let spec = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
        let first = spec[..<dash].trimmingCharacters(in: .whitespaces), last = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        func number(_ text: String) -> Int? { text.isEmpty || !text.allSatisfy(\.isASCII) || !text.allSatisfy(\.isNumber) ? nil : Int(text) }
        if first.isEmpty {
            guard let suffix = number(last), suffix > 0 else { return nil }
            return max(0, count - suffix)..<count
        }
        guard let start = number(first), start < count else { return nil }
        if last.isEmpty { return start..<count }
        guard let end = number(last), end >= start else { return nil }
        return start..<(min(end, count - 1) + 1)
    }

    /// The page's HTML for an image reference: stored media as `<img>` (or
    /// `<video>` for MP4) from the page's own scheme, a picture the reviewer
    /// pasted into a comment (#256) from the goal's discussion assets; anything
    /// else as text.
    public static func html(_ target: String, alt: String) -> String {
        let stored = target.hasPrefix(scheme + ":") ? String(target.dropFirst(scheme.count + 1)) : ""
        guard isName(stored) else {
            guard target.hasPrefix("assets/"), let pasted = LedgerMarkdown.imageURL(target) else { return LedgerMarkdown.escape("![\(alt)](\(target))") }
            return "<img class=\"media\" loading=\"lazy\" src=\"\(LedgerMarkdown.escape(pasted.absoluteString))\" alt=\"\(LedgerMarkdown.escape(alt))\">"
        }
        let source = LedgerMarkdown.escape(scheme + "://media/" + stored), label = LedgerMarkdown.escape(alt)
        if stored.hasSuffix(".mp4") {
            return "<video class=\"media\" controls preload=\"metadata\" src=\"\(source)\" title=\"\(label)\"></video>" + (alt.isEmpty ? "" : "<span class=\"caption\">\(label)</span>")
        }
        return "<img class=\"media\" loading=\"lazy\" src=\"\(source)\" alt=\"\(label)\">" + (alt.isEmpty ? "" : "<span class=\"caption\">\(label)</span>")
    }
}

extension Coordinator {
    /// A goal's stored review pictures (R4-6): a folder of its own beside the goals'
    /// discussions, so a page shows only pictures saved for its goal.
    public func reviewMediaFolder(_ goalID: String) -> URL? {
        guard (1...64).contains(goalID.count), goalID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return goalLedgerURL(goalID)?.deletingLastPathComponent().appendingPathComponent("review-media").appendingPathComponent(goalID)
    }
}
