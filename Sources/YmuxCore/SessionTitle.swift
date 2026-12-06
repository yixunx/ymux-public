import Foundation

extension Coordinator {
    /// Used by assignment and archived-worker reuse. Explicit invalid
    /// values are rejected rather than silently retaining an obsolete title.
    static func assignmentTitle(_ value: Any?) throws -> String? {
        guard let value else { return nil }
        guard let text = value as? String else { throw YmuxError.message("A session title must be text") }
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200, !title.contains("\0") else {
            throw YmuxError.message("Use a session title of 1–200 characters")
        }
        return title
    }
}
