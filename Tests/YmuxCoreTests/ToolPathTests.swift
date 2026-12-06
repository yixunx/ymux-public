import XCTest
@testable import YmuxCore

/// A tool's path in Settings with stray whitespace is still that tool (#240).
@MainActor final class ToolPathTests: XCTestCase {
    private func coordinator() throws -> (Coordinator, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-tool-path-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (try Coordinator(directory: root.appendingPathComponent("data")), root)
    }

    func testWhitespaceAroundAToolPathDoesNotLookLikeAMissingInstall() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.settings.executable = " /usr/bin/true\n"
        XCTAssertNil(c.providerProblem(.codex))
        c.state.settings.claudeExecutable = "\t/usr/bin/true "
        XCTAssertEqual(c.claudeExecutable, "/usr/bin/true")
        XCTAssertNil(c.providerProblem(.claude))
        XCTAssertTrue(c.canStartWork(provider: .claude))
    }

    func testASpaceInsideAToolPathIsKept() throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.settings.claudeExecutable = " /Users/me/My Tools/claude "
        XCTAssertEqual(c.claudeExecutable, "/Users/me/My Tools/claude")
    }

    func testConnectStartsCodexAtThePathWithoutItsWhitespace() async throws {
        let (c, root) = try coordinator(); defer { try? c.host.stopOwned(); try? FileManager.default.removeItem(at: root) }
        let started = root.appendingPathComponent("started"), codex = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\necho \"$1\" >> '\(started.path)'\nexit 1\n".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        c.state.settings.executable = " " + codex.path
        do { try await c.connect(); XCTFail("The stand-in for Codex exits, so connecting should fail") }
        catch { XCTAssertFalse(error.localizedDescription.contains("isn't installed"), error.localizedDescription) }
        XCTAssertTrue(try String(contentsOf: started, encoding: .utf8).contains("app-server"))
    }

    func testAToolThatIsReallyMissingIsReportedWithoutTheWhitespace() async throws {
        let (c, root) = try coordinator(); defer { try? FileManager.default.removeItem(at: root) }
        c.state.settings.executable = " /nonexistent/codex\n"
        XCTAssertEqual(c.providerProblem(.codex), CodexHost.missingMessage("/nonexistent/codex"))
        do { try await c.connect(); XCTFail("Codex is missing") }
        catch { XCTAssertEqual(error.localizedDescription, CodexHost.missingMessage("/nonexistent/codex")) }
    }
}
