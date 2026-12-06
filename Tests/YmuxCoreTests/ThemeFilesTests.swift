import XCTest
@testable import YmuxCore

/// Themes an agent writes as files in the data folder's `themes` folder (#207).
final class ThemeFilesTests: XCTestCase {
    override func tearDown() { ThemeFiles.loaded = [] }

    @MainActor func testFolderThemesLoadReloadAndReportProblems() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-themes-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        c.startThemeFiles(); defer { c.stopThemeFiles() }
        let folder = dir.appendingPathComponent("themes")
        // The README for agents names the folder and every key and role; the examples are valid theme files.
        let readme = try String(contentsOf: folder.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertTrue(readme.contains(folder.path) && readme.contains("status.txt") && readme.contains("gh issue create -R yixunx/ymux"))
        for role in WorkspaceTheme.Role.allCases { XCTAssertTrue(readme.contains("`\(role.rawValue)`"), role.rawValue) }
        for builtIn in WorkspaceTheme.allCases {
            let example = try ThemeFiles.theme(Data(contentsOf: folder.appendingPathComponent("examples/\(builtIn.id).json")), name: builtIn.id)
            var same = example; same.rawValue = builtIn.rawValue
            XCTAssertEqual(same, builtIn, "an example file loads as the built-in theme it shows")
        }
        XCTAssertTrue(c.themeFiles.themes.isEmpty, "examples aren't loaded as themes")
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("status.txt"), encoding: .utf8).contains("(no theme files yet)"))

        // A file with only the required colors: canvas and terminal follow the background, roles are derived.
        try Data(##"{"title": "Forest", "background": "#10140f", "surface": "18201a", "raised": "#203024", "accent": "#7fd17f", "code": "#0c100b", "foreground": "#e8f0e8", "roles": {"codeComment": "#9fb59f"}}"##.utf8)
            .write(to: folder.appendingPathComponent("forest.json"))
        try Data(##"{"background": "#000000", "sidebar": "#111111"}"##.utf8).write(to: folder.appendingPathComponent("typo.json"))
        try Data("not json".utf8).write(to: folder.appendingPathComponent("broken.json"))
        try Data(#"{"background": "000000"}"#.utf8).write(to: folder.appendingPathComponent("bad name.json"))
        c.reloadThemeFiles()
        let forest = try XCTUnwrap(c.state.settings.workspaceThemes.first { $0.id == "file-forest" })
        XCTAssertEqual(forest.title, "Forest"); XCTAssertEqual(forest.canvas, "10140f"); XCTAssertEqual(forest.terminal, "10140f"); XCTAssertEqual(forest.surface, "18201a")
        XCTAssertEqual(forest.color(.codeComment), "9fb59f"); XCTAssertEqual(forest.color(.text), "e8f0e8")
        XCTAssertEqual(ReviewPage.syntaxColors(forest)["comment"], "9fb59f")
        XCTAssertEqual(Set(c.themeFiles.errors.keys), ["typo.json", "broken.json", "bad name.json"])
        XCTAssertTrue(c.themeFiles.errors["typo.json"]!.contains("Unknown key sidebar"), c.themeFiles.errors["typo.json"]!)
        XCTAssertTrue(c.themeFiles.errors["bad name.json"]!.contains("letters, digits"))
        let status = try String(contentsOf: folder.appendingPathComponent("status.txt"), encoding: .utf8)
        XCTAssertTrue(status.contains("OK    forest.json: \"Forest\" (id file-forest)") && status.contains("ERROR typo.json: Unknown key sidebar"), status)

        // Chosen, it is the workspace theme; an edit changes it; without the file ymux falls back to Classic and keeps the choice.
        c.state.settings.theme = "file-forest"
        XCTAssertEqual(c.state.settings.workspaceTheme.background, "10140f")
        try Data(##"{"title": "Forest", "background": "#141a13", "surface": "18201a", "raised": "#203024", "accent": "#7fd17f", "code": "#0c100b", "foreground": "#e8f0e8"}"##.utf8)
            .write(to: folder.appendingPathComponent("forest.json"))
        c.reloadThemeFiles()
        XCTAssertEqual(c.state.settings.workspaceTheme.background, "141a13")
        // A broken edit keeps the last version that loaded, and says so.
        try Data(##"{"title": "Forest", "background": "#ff0000", "surface": "18201a"}"##.utf8).write(to: folder.appendingPathComponent("forest.json"))
        c.reloadThemeFiles()
        XCTAssertEqual(c.state.settings.workspaceTheme.background, "141a13")
        XCTAssertEqual(c.themeFiles.kept, ["forest.json"])
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("status.txt"), encoding: .utf8).contains("ERROR forest.json: Missing raised, accent, code, foreground (ymux keeps showing the last version that loaded)"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("forest.json"))
        c.reloadThemeFiles()
        XCTAssertEqual(c.state.settings.workspaceTheme, .classic)
        XCTAssertEqual(c.state.settings.theme, "file-forest")
        // A file can't take a built-in's or a custom theme's ID.
        XCTAssertTrue(c.state.settings.workspaceThemes.allSatisfy { !$0.id.hasPrefix(ThemeFiles.idPrefix) || $0.id.count > ThemeFiles.idPrefix.count })
    }

    func testFileColorsAreValidated() {
        for (json, problem) in [(#"{"background": "red", "surface": "1", "raised": "1", "accent": "1", "code": "1", "foreground": "1"}"#, "six hexadecimal"),
                                (#"{"background": "000000"}"#, "Missing surface"),
                                (#"{"background": "000000", "surface": "000000", "raised": "000000", "accent": "000000", "code": "000000", "foreground": "ffffff", "terminalPalette": ["000000"]}"#, "16"),
                                (#"{"background": "000000", "surface": "000000", "raised": "000000", "accent": "000000", "code": "000000", "foreground": "ffffff", "roles": {"sparkle": "000000"}}"#, "Unknown theme color"),
                                (#"[1, 2]"#, "one JSON object")] {
            XCTAssertThrowsError(try ThemeFiles.theme(Data(json.utf8), name: "x")) { XCTAssertTrue($0.localizedDescription.contains(problem), $0.localizedDescription) }
        }
    }
}
