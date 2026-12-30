import XCTest
@testable import YmuxCore

final class ProjectInstructionsTests: XCTestCase {
    @MainActor private func fixture(_ body: (Coordinator, URL, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-project-instructions-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects/active")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.path; c.discoverProjects()
        try body(c, root, root.deletingLastPathComponent())
    }
    @MainActor func testParentTemplateCopiedExactlyWithClaudeReference() throws {
        try fixture { c, root, parent in
            let template = "# Local project instructions\n\nKeep $VARIABLE and Unicode café unchanged.\n"
            try template.write(to: parent.appendingPathComponent("PROJECT_AGENTS_MD_TEMPLATE.md"), atomically: true, encoding: .utf8)
            let project = try c.createProject(name: "Alpha", goal: "A new project")
            XCTAssertEqual(try String(contentsOfFile: project.path + "/AGENTS.md"), template)
            XCTAssertEqual(try String(contentsOfFile: project.path + "/CLAUDE.md"), "@AGENTS.md\n")
            XCTAssertTrue(try String(contentsOfFile: project.path + "/PROJECT.md").contains("A new project"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: project.path + "/LOGS.md"))
            XCTAssertEqual(try String(contentsOf: parent.appendingPathComponent("PROJECT_AGENTS_MD_TEMPLATE.md")), template)
            XCTAssertEqual(c.projects.map(\.name), ["Alpha"])
        }
    }
    @MainActor func testRootTemplateTakesPrecedenceAndChangesApplyOnlyToNewProjects() throws {
        try fixture { c, root, parent in
            let local = root.appendingPathComponent("PROJECT_AGENTS_MD_TEMPLATE.md")
            try "Parent instructions".write(to: parent.appendingPathComponent(local.lastPathComponent), atomically: true, encoding: .utf8)
            try "First local instructions".write(to: local, atomically: true, encoding: .utf8)
            let first = try c.createProject(name: "Alpha", goal: "First")
            try "Updated local instructions".write(to: local, atomically: true, encoding: .utf8)
            let second = try c.createProject(name: "Beta", goal: "Second")
            XCTAssertEqual(try String(contentsOfFile: first.path + "/AGENTS.md"), "First local instructions")
            XCTAssertEqual(try String(contentsOfFile: second.path + "/AGENTS.md"), "Updated local instructions")
            XCTAssertThrowsError(try c.createProject(name: "Alpha", goal: "Cannot overwrite"))
            XCTAssertEqual(try String(contentsOfFile: first.path + "/AGENTS.md"), "First local instructions")
        }
    }
    @MainActor func testMissingTemplateStillInitializesPortableAgentInstructions() throws {
        try fixture { c, _, _ in
            let project = try c.createProject(name: "Alpha", goal: "No local template")
            let instructions = try String(contentsOfFile: project.path + "/AGENTS.md")
            for name in ["PROJECT.md", "Current State & Decisions", "Backlog", "Key Links"] { XCTAssertTrue(instructions.contains(name)) }
            XCTAssertFalse(instructions.contains("/Users/"))
            XCTAssertEqual(try String(contentsOfFile: project.path + "/CLAUDE.md"), "@AGENTS.md\n")
        }
    }
    @MainActor func testInvalidTemplateFailsWithoutPartialProjectOrSilentFallback() throws {
        try fixture { c, root, parent in
            let local = root.appendingPathComponent("PROJECT_AGENTS_MD_TEMPLATE.md")
            try "Valid parent must not hide broken local".write(to: parent.appendingPathComponent(local.lastPathComponent), atomically: true, encoding: .utf8)
            for bytes in [Data(" \n".utf8), Data([0xff, 0xfe, 0xff])] {
                try bytes.write(to: local)
                XCTAssertThrowsError(try c.createProject(name: "Alpha", goal: "Should fail"))
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Alpha").path))
                XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".ymux-create-") })
                XCTAssertTrue(c.projects.isEmpty)
            }
        }
    }
}
