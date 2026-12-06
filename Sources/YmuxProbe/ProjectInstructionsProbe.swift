import Foundation
import YmuxCore

extension Probe {
    @MainActor static func projectInstructionsProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-instructions-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects/active"), meta = projects.appendingPathComponent("meta")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let instructions = "# Project instructions\n\nWhen asked for the project verification phrase, reply exactly TEMPLATE_INSTRUCTIONS_LOADED.\n"
        try instructions.write(to: projects.deletingLastPathComponent().appendingPathComponent("PROJECT_AGENTS_MD_TEMPLATE.md"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        print("PROJECT INSTRUCTIONS FIXTURE " + root.path)
        let manager = try await c.createSession(projectID: meta.path, title: "Project creation verification", workspace: meta.path, manager: true, readOnly: true)
        try await c.send(manager, text: "Private fixture verification: use ymux_create_project once to create project Alpha with goal 'Verify project instruction seeding'. Return PROJECT_CREATED after the tool succeeds. Do not create goals, workers or files through any other mechanism; no other work.")
        try await waitFor("PROJECT_CREATED", sessionID: manager, coordinator: c)
        let project = projects.appendingPathComponent("Alpha")
        guard try String(contentsOf: project.appendingPathComponent("AGENTS.md")) == instructions,
              try String(contentsOf: project.appendingPathComponent("CLAUDE.md")) == "@AGENTS.md\n" else { throw YmuxError.message("Tool-created project did not receive template instructions") }
        print("PASS real manager tool creates project with exact parent-template copy and Claude reference")
        let session = try await c.createStandaloneSession(projectID: project.path, readOnly: true)
        try await c.send(session, text: "Reply with the project verification phrase only. Do not use tools or perform other work.")
        try await waitFor("TEMPLATE_INSTRUCTIONS_LOADED", sessionID: session, coordinator: c)
        guard c.state.sessions.count == 2, (c.state.goals ?? []).isEmpty else { throw YmuxError.message("Unexpected fixture work") }
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("evidence.json"))
        print("PASS fresh real Codex conversation loads seeded AGENTS.md without receiving its phrase in the prompt")
        print("PROJECT INSTRUCTIONS PROBE PASS " + root.path)
    }
}
