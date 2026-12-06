import Foundation
import YmuxCore

extension Probe {
    @MainActor static func ledgerLinksFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ledger-links-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/links")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.discoverProjects()
        // The caller supplies an existing note to open. No real project data is changed.
        guard let flag = CommandLine.arguments.firstIndex(of: "--note"), CommandLine.arguments.indices.contains(flag + 1) else { throw YmuxError.message("Pass --note with an existing vault file") }
        let note = CommandLine.arguments[flag + 1]
        let url = try GoalArtifact.parse([["title": "Note", "path": note]])[0].url
        var path = URLComponents(); path.scheme = "obsidian"; path.host = "open"
        path.queryItems = [URLQueryItem(name: "path", value: note)]
        let body = """
        # Obsidian link verification

        [Markdown note](\(url))

        Bare URL: \(url)

        <\(url)>

        [Absolute-path note](\(path.url!.absoluteString))

        Code stays text: `\(url)`

        [Blocked mutation](obsidian://new?vault=Notes&file=DoNotCreate&content=bad)
        """
        let goal = try c.createGoal(title: "Obsidian links fixture", detail: body, projectIDs: [project.path], workState: .human, humanAction: "Inspect links without sending a reply")
        try c.saveGoalLedgerDraft(goal.id, draft: GoalLedgerDraft(text: body))
        print("NATIVE_DATA " + c.directory.path)
        print("GOAL " + goal.id)
    }
}
