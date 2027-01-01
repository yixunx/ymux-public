import Foundation

/// Locate just the top-level status scalar. Keeping ranges into the original text lets us
/// change it without serializing YAML (which would change comments, quoting and key order).
struct ProjectFrontmatter {
    private let text: String
    private var closing: String.Index?
    private var indent = ""
    private var value: Substring?
    private var problem: String?
    private(set) var unterminated = false

    var archived: Bool {
        guard closing != nil, let value else { return false }
        return ["archived", "done", "completed", "retired"].contains(value.trimmingCharacters(in: .whitespaces).lowercased())
    }

    init(_ text: String) {
        self.text = text
        var rest = text.dropFirst(text.first == "\u{feff}" ? 1 : 0)
        guard rest.hasPrefix("---") else { return }
        var first = true, foundKey = false
        while !rest.isEmpty {
            let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            let line = rest[..<end]
            rest = rest[end...].dropFirst() // CRLF is one Swift Character.
            if line.hasPrefix("---"), line.dropFirst(3).allSatisfy(\.isWhitespace) {
                if first { first = false; continue }
                closing = line.startIndex
                return
            }
            if first { return }
            let content = line.drop(while: \.isWhitespace)
            guard !content.isEmpty, content.first != "#" else { continue }
            if !foundKey { indent = String(line[..<content.startIndex]); foundKey = true }
            guard line[..<content.startIndex] == indent, let colon = content.firstIndex(of: ":"),
                  content[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "status" else { continue }
            guard value == nil else { problem = "Duplicate status keys"; continue }
            let tail = content[content.index(after: colon)...].drop(while: \.isWhitespace)
            if let quote = tail.first, quote == "'" || quote == "\"" {
                let start = tail.index(after: tail.startIndex)
                guard let stop = tail[start...].firstIndex(of: quote) else { problem = "Unclosed status quote"; continue }
                let suffix = tail[stop...].dropFirst().drop(while: \.isWhitespace)
                guard suffix.isEmpty || suffix.first == "#" else { problem = "Expected a single status value"; continue }
                value = tail[start..<stop]
            } else {
                let scalar = tail.prefix { $0 != "#" }
                let stop = scalar.lastIndex { !$0.isWhitespace }.map { scalar.index(after: $0) } ?? scalar.startIndex
                value = scalar[..<stop]
            }
        }
        unterminated = true
    }

    func setting(archived: Bool) throws -> String {
        if unterminated { throw YmuxError.message("Unclosed frontmatter") }
        if let problem { throw YmuxError.message(problem) }
        let status = archived ? "archived" : "active"
        var result = text
        if let value {
            let before = text[..<value.startIndex].last == ":" ? " " : ""
            let after = text[value.endIndex...].first == "#" ? " " : ""
            result.replaceSubrange(value.startIndex..<value.endIndex, with: before + status + after)
        } else {
            let newline = String(text.first(where: \.isNewline) ?? "\n")
            let line = indent + "status: " + status + newline
            if let closing {
                result.insert(contentsOf: line, at: closing)
            } else {
                let start = text.first == "\u{feff}" ? text.index(after: text.startIndex) : text.startIndex
                result.insert(contentsOf: "---" + newline + line + "---" + newline, at: start)
            }
        }
        return result
    }
}

/// A successful atomic replacement and the bytes needed to undo it if a later write fails.
struct ProjectStatusEdit {
    private let file: URL
    private let original: Data?
    private let replacement: Data

    static func apply(_ project: Project, archived: Bool) throws -> ProjectStatusEdit? {
        let file = URL(fileURLWithPath: project.path).appendingPathComponent("PROJECT.md")
        let fm = FileManager.default
        do {
            let original: Data?
            do {
                let attributes = try fm.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw YmuxError.message("Expected a regular file")
                }
                original = try Data(contentsOf: file)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                original = nil
            }
            let data = original ?? Data()
            // Foundation's String(data:encoding:) strips a leading UTF-8 BOM on macOS.
            let text = String(decoding: data, as: UTF8.self)
            guard data.elementsEqual(text.utf8) else { throw YmuxError.message("Expected UTF-8") }
            let header = ProjectFrontmatter(text)
            guard header.archived != archived else { return nil }
            guard fm.isWritableFile(atPath: project.path), original == nil || fm.isWritableFile(atPath: file.path) else {
                throw YmuxError.message("The file or its folder isn't writable")
            }
            let replacement = Data(try header.setting(archived: archived).utf8)
            try replacement.write(to: file, options: .atomic)
            return ProjectStatusEdit(file: file, original: original, replacement: replacement)
        } catch {
            throw YmuxError.message("Could not update \(file.path): \(error.localizedDescription)")
        }
    }

    func undo() throws {
        guard try Data(contentsOf: file) == replacement else {
            throw YmuxError.message("\(file.path) changed during the operation")
        }
        if let original { try original.write(to: file, options: .atomic) }
        else { try FileManager.default.removeItem(at: file) }
    }
}
