import XCTest
@testable import YmuxCore

@MainActor final class RepositoryFoldersTests: XCTestCase {
    private let list = "ymux_list_repository_folders", set = "ymux_set_repository_folders"
    private func directory(_ root: URL, _ name: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return FolderTrust.canonical(url.path)
    }

    private func call(_ f: HibernationFixture, _ session: String, _ name: String, _ args: Object = [:],
                      refusal: String? = nil, file: StaticString = #filePath, line: UInt = #line) async throws -> Object {
        let result = await f.c.executeTool(id: 1, params: ["threadId": f.session(session).threadID,
            "callId": UUID().uuidString, "tool": name, "arguments": args])
        let text = string((result["contentItems"] as? [Object])?.first?["text"])
        XCTAssertEqual(result["success"] as? Bool, refusal == nil, text, file: file, line: line)
        if let refusal {
            XCTAssertTrue(text.contains(refusal), text, file: file, line: line)
            return [:]
        }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, file: file, line: line)
    }

    func testToolsByRoleAndHostSettingsAcrossRestart() async throws {
        let f = try HibernationFixture()
        defer { f.tearDown() }
        let git = try directory(f.root, "source"), a = try directory(f.root, "A"), b = try directory(f.root, "B")
        try FileManager.default.createSymbolicLink(atPath: f.root.path + "/alias", withDestinationPath: a)
        f.c.moveHome = f.root
        f.c.terminalEnvironment = ["GIT_ROOT": git]
        for tool in [list, set] {
            for id in [f.manager, f.lead, f.worker] {
                let offered = Coordinator.dynamicTools(for: f.session(id)).contains { string($0["name"]) == tool }
                XCTAssertEqual(offered, id != f.worker)
            }
            _ = try await call(f, f.worker, tool, tool == set ? ["folders": [a]] : [:], refusal: "require a manager")
        }
        let initial = try await call(f, f.manager, list)
        XCTAssertEqual(initial["source"] as? String, "default")
        XCTAssertEqual(initial["git_root"] as? String, git)
        XCTAssertEqual(initial["folders"] as? [String], [])
        XCTAssertEqual(initial["effective_agy_folders"] as? [String], [git])
        let saved = try await call(f, f.lead, set, ["folders": ["~/B", "~/A", "~/alias", a + "/.", b]])
        XCTAssertEqual(saved["source"] as? String, "settings")
        XCTAssertEqual(saved["folders"] as? [String], [b, a])
        XCTAssertEqual(saved["effective_agy_folders"] as? [String], [b, a])
        XCTAssertTrue(string(saved["message"]).contains("new or resumed Antigravity"))
        XCTAssertEqual(f.c.view.state.settings.repositoryFolders, [b, a])
        try await f.restart()
        f.c.moveHome = f.root
        f.c.terminalEnvironment = ["GIT_ROOT": git]
        let reloaded = try await call(f, f.lead, list)
        XCTAssertEqual(reloaded["folders"] as? [String], [b, a])
        let edited = try await call(f, f.manager, set, ["add": [git, b], "remove": ["~/alias"]])
        XCTAssertEqual(edited["folders"] as? [String], [b, git])
        try FileManager.default.removeItem(atPath: b)
        let offline = try await call(f, f.manager, list)
        XCTAssertEqual(offline["folders"] as? [String], [b, git])
        XCTAssertEqual(offline["effective_agy_folders"] as? [String], [git])
        let trimmed = try await call(f, f.lead, set, ["remove": [b]])
        XCTAssertEqual(trimmed["folders"] as? [String], [git])
        let cleared = try await call(f, f.manager, set, ["folders": [String]()])
        XCTAssertEqual(cleared["folders"] as? [String], [])
        XCTAssertEqual(cleared["source"] as? String, "default")
        XCTAssertEqual(cleared["effective_agy_folders"] as? [String], [git])
        f.c.state.goals![0].status = "done"
        _ = try await call(f, f.lead, list)
        _ = try await call(f, f.lead, set, ["add": [a]], refusal: "snoozed/done")
    }

    func testInvalidEditsAreRejectedWithoutReplacingTheList() async throws {
        let f = try HibernationFixture()
        defer { f.tearDown() }
        let a = try directory(f.root, "A"), b = try directory(f.root, "B")
        let file = f.root.appendingPathComponent("file")
        try Data().write(to: file)
        f.c.moveHome = f.root
        f.c.terminalEnvironment = ["GIT_ROOT": ""]
        let empty = try await call(f, f.manager, list)
        XCTAssertTrue(empty["git_root"] is NSNull)
        XCTAssertEqual(empty["effective_agy_folders"] as? [String], [])
        _ = try await call(f, f.manager, set, ["folders": [a]])
        let invalid: [(Object, String)] = [
            ([:], "folders alone"), (["folders": [], "add": [b]], "folders alone"),
            (["folders": [b], "remove": []], "folders alone"), (["add": []], "Supply a path"),
            (["add": [a], "remove": ["~/A"]], "both add and remove"),
            (["folders": a], "array"), (["add": [false]], "array"), (["remove": NSNull()], "array"),
            (["add": [b, "relative"]], "absolute"), (["folders": [a + "\0b"]], "NUL"),
            (["remove": ["~"]], "absolute"), (["folders": ["/"]], "root"), (["add": ["/./"]], "root"),
            (["folders": ["~/missing"]], "existing directory"), (["add": [b, "~/missing"]], "existing directory"),
            (["add": [file.path]], "existing directory"), (["folders": [file.path]], "existing directory")
        ]
        for (args, error) in invalid {
            _ = try await call(f, f.lead, set, args, refusal: error)
            XCTAssertEqual(f.c.view.state.settings.repositoryFolders, [a])
        }
    }

    func testYmuxdFileOverridesSettingsAndSurvivesRestart() async throws {
        let f = try HibernationFixture()
        defer { f.tearDown() }
        let file = f.root.appendingPathComponent("config/ymux/repository-folders.json")
        let a = try directory(f.root, "A"), b = try directory(f.root, "B")
        f.c.moveHome = f.root
        f.c.useRepositoryFoldersFile(file) { XCTFail($0) }
        _ = try await call(f, f.manager, set, ["add": ["~/A"]])
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: file)), [a])
        try await f.restart()
        f.c.moveHome = f.root
        f.c.terminalEnvironment = ["GIT_ROOT": b]
        f.c.state.settings.repositoryFolders = [b]
        f.c.useRepositoryFoldersFile(file) { XCTFail($0) }
        let reloaded = try await call(f, f.lead, list)
        XCTAssertEqual(reloaded["folders"] as? [String], [a])
        XCTAssertEqual(reloaded["source"] as? String, "repository-folders.json")
        XCTAssertEqual(reloaded["effective_agy_folders"] as? [String], [a])
        let edited = try await call(f, f.lead, set, ["add": ["~/B", "~/A"]])
        XCTAssertEqual(edited["folders"] as? [String], [a, b])
        XCTAssertEqual(f.c.state.settings.repositoryFolders, [a, b])
        XCTAssertEqual(f.c.moveRepositoryFolderOverrides, [a, b])
        XCTAssertEqual(f.c.moveRepositoryRoots(gitRoot: b).map(FolderTrust.canonical), [a, b])
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: file)), [a, b])
        _ = try await call(f, f.manager, set, ["folders": []])
        f.c.useRepositoryFoldersFile(file) { XCTFail($0) }
        XCTAssertEqual(f.c.moveRepositoryFolderOverrides, [])
        XCTAssertGreaterThan(f.c.moveRepositoryRoots(gitRoot: b).count, 1)
        let cleared = try await call(f, f.lead, list)
        XCTAssertEqual(cleared["effective_agy_folders"] as? [String], [b])
        try JSONEncoder().encode(["~/A", "relative", "/", "~/missing"]).write(to: file)
        var warning = ""
        f.c.useRepositoryFoldersFile(file) { warning = $0 }
        XCTAssertTrue(warning.contains("Goal moves will use defaults"))
        let mixed = try await call(f, f.lead, list)
        XCTAssertEqual(mixed["effective_agy_folders"] as? [String], [a])
        XCTAssertEqual(f.c.moveRepositoryRoots(gitRoot: b).first.map(FolderTrust.canonical), b)
        try FileManager.default.removeItem(at: file)
        f.c.useRepositoryFoldersFile(file) { XCTFail($0) }
        let removed = try await call(f, f.lead, list)
        XCTAssertEqual(removed["source"] as? String, "default")
        XCTAssertEqual(removed["effective_agy_folders"] as? [String], [b])
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try f.c.repositoryFoldersTool(set, args: ["add": [a]], environment: [:]))
        XCTAssertNil(f.c.moveRepositoryFolderOverrides)
        XCTAssertNil(f.c.state.settings.repositoryFolders)
    }
}
