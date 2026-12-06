import Foundation

/// New projects receive a snapshot of the local convention, never a live link.
enum ProjectInstructions {
    static func seed(in directory: URL, projectRoot: URL) throws {
        let filename = "PROJECT_AGENTS_MD_TEMPLATE.md"
        // Supports a flat catalog and the vault's _Projects_/active layout.
        let candidates = [projectRoot.appendingPathComponent(filename), projectRoot.deletingLastPathComponent().appendingPathComponent(filename)]
        let instructions: String
        if let template = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            do {
                instructions = try String(contentsOf: template, encoding: .utf8)
                guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw YmuxError.message("Template is empty") }
            } catch { throw YmuxError.message("Cannot read project instructions template at \(template.path): \(error.localizedDescription)") }
        } else { instructions = fallback }
        try instructions.write(to: directory.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "@AGENTS.md\n".write(to: directory.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
    }
    private static let fallback = """
    You are responsible for this project. Read PROJECT.md to understand its goal, context and current work.

    Before starting a task, add a TODO in PROJECT.md if needed. Complete the TODO after verification and update the project notes with relevant decisions.

    Keep PROJECT.md's Deliverables section current: record each shipped artifact with its link, a short description and the date.

    Update LOGS.md whenever work is finished, with the newest entries first. Preserve existing project files and user edits.

    Read applicable AGENTS.md instructions before changing code in a repository. Follow the user's authorized scope and record actual verification and remaining limitations.

    """
}
