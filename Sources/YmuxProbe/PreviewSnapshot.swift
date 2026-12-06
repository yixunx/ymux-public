import Foundation
import YmuxCore

extension Probe {
    /// Prepares a copied production database for the Preview app: agents can't
    /// start, and every goal archive points at a private copy instead of the vault.
    @MainActor static func previewSnapshot() throws {
        guard let flag = CommandLine.arguments.firstIndex(of: "--preview-snapshot"), CommandLine.arguments.indices.contains(flag + 1) else {
            throw YmuxError.message("Pass --preview-snapshot <copied data directory>")
        }
        let dir = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
        let c = try Coordinator(directory: dir)
        c.state.settings.executable = dir.appendingPathComponent("agents-off/codex").path
        c.state.settings.claudeExecutable = dir.appendingPathComponent("agents-off/claude").path
        let copies = dir.appendingPathComponent("vault-copy")
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        var mapped: [String: String] = [:]
        for i in (c.state.goals ?? []).indices {
            guard let base = c.state.goals?[i].ledgerDirectory else { continue }
            if mapped[base] == nil {
                let destination = copies.appendingPathComponent(String(mapped.count))
                if FileManager.default.fileExists(atPath: base) { try FileManager.default.copyItem(atPath: base, toPath: destination.path) }
                else { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) }
                mapped[base] = destination.path
            }
            c.state.goals?[i].ledgerDirectory = mapped[base]
        }
        for i in c.state.sessions.indices { c.state.sessions[i].terminalPID = nil }
        try c.persist("preview.snapshot")
        print("PREVIEW_SNAPSHOT \(dir.path) goals=\(c.state.goals?.count ?? 0) sessions=\(c.state.sessions.count) archives=\(mapped.count)")
    }
}
