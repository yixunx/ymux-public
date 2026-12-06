import XCTest
@testable import YmuxCore

/// The Settings theme picker (#262): which tiles it shows, in which group, and where the arrow keys go.
final class ThemeGalleryTests: XCTestCase {
    private func theme(_ id: String, light: Bool) -> WorkspaceTheme {
        var theme = WorkspaceTheme.classic
        theme.rawValue = id; theme.title = id.uppercased()
        theme.background = light ? "f7f7f2" : "1a1a1a"
        return theme
    }

    func testEveryBuiltInThemeAppearsOnceInItsAppearanceGroupInSettingsOrder() {
        let gallery = ThemeGallery(Settings().workspaceThemes, columns: 3)
        XCTAssertEqual(gallery.groups.map(\.title), ["Dark", "Light"])
        let shown = gallery.groups.flatMap(\.themes)
        XCTAssertEqual(Set(shown.map(\.id)), Set(WorkspaceTheme.allCases.map(\.id)))
        XCTAssertEqual(shown.count, WorkspaceTheme.allCases.count)
        XCTAssertTrue(gallery.groups[0].themes.allSatisfy { !$0.isLightAppearance })
        XCTAssertTrue(gallery.groups[1].themes.allSatisfy(\.isLightAppearance))
        XCTAssertTrue(gallery.groups[1].themes.contains(.githubLight))
        // Within a group, the order Settings lists them in.
        for group in gallery.groups {
            XCTAssertEqual(group.themes.map(\.id), WorkspaceTheme.allCases.filter { $0.isLightAppearance == (group.title == "Light") }.map(\.id))
        }
        XCTAssertEqual(gallery.groups[0].themes.first, .classic)
    }

    func testThemesAddedToTheListShowUpWithTheirSourceAndGroup() throws {
        // A saved custom theme and a theme file, as Settings would list them.
        var settings = Settings()
        let custom = try WorkspaceTheme.githubLight.duplicate().validatedCustomTheme()
        settings.customThemes = [custom]
        let file = try ThemeFiles.theme(Data(##"{"title": "Paper Night", "background": "10140f", "surface": "182018", "raised": "202820", "accent": "88cc88", "code": "0c100c", "foreground": "e0e8e0"}"##.utf8), name: "paper-night")
        let gallery = ThemeGallery(settings.workspaceThemes + [file], columns: 4)
        let light = try XCTUnwrap(gallery.groups.first { $0.title == "Light" })
        let dark = try XCTUnwrap(gallery.groups.first { $0.title == "Dark" })
        XCTAssertEqual(light.themes.last?.id, custom.id)
        XCTAssertEqual(dark.themes.last?.id, "file-paper-night")
        XCTAssertNil(ThemeGallery.source(of: .nord))
        XCTAssertEqual(ThemeGallery.source(of: custom), "Custom")
        XCTAssertEqual(ThemeGallery.source(of: file), "File")
        XCTAssertEqual(ThemeGallery.accessibilityDetail(of: .nord), "Dark theme")
        XCTAssertEqual(ThemeGallery.accessibilityDetail(of: custom), "Light theme, custom")
        XCTAssertEqual(ThemeGallery.accessibilityDetail(of: file), "Dark theme, from a theme file")
    }

    func testOnlyNonEmptyGroupsAreShown() {
        XCTAssertEqual(ThemeGallery([theme("a", light: false), theme("b", light: false)], columns: 3).groups.map(\.title), ["Dark"])
        XCTAssertEqual(ThemeGallery([theme("a", light: true)], columns: 3).groups.map(\.title), ["Light"])
        XCTAssertTrue(ThemeGallery([], columns: 3).groups.isEmpty)
        XCTAssertNil(ThemeGallery([], columns: 3).theme(after: "classic", .right))
    }

    /// Dark: d0 d1 d2 / d3 d4 (a short last row). Light: l0 l1 l2 / l3.
    func testArrowKeysMoveThroughTheGridAndAcrossGroups() {
        let themes = (0..<5).map { theme("d\($0)", light: false) } + (0..<4).map { theme("l\($0)", light: true) }
        // Mixed order in the source list doesn't matter: groups keep each kind's order.
        let gallery = ThemeGallery([themes[5]] + themes[0..<5] + themes[6...], columns: 3)
        func go(_ id: String, _ move: ThemeGallery.Move) -> String? { gallery.theme(after: id, move) }
        // Left and right read across rows and groups.
        XCTAssertEqual(go("d2", .right), "d3")
        XCTAssertEqual(go("d4", .right), "l0")
        XCTAssertEqual(go("l0", .left), "d4")
        XCTAssertNil(go("d0", .left))
        XCTAssertNil(go("l3", .right))
        // Down keeps the column; a short row takes its last tile.
        XCTAssertEqual(go("d0", .down), "d3")
        XCTAssertEqual(go("d2", .down), "d4")
        // From the last row, down enters the next group's first row in the same column.
        XCTAssertEqual(go("d4", .down), "l1")
        XCTAssertEqual(go("d3", .down), "l0")
        XCTAssertEqual(go("l1", .down), "l3")
        XCTAssertNil(go("l3", .down))
        // Up mirrors it into the previous group's last row.
        XCTAssertEqual(go("d3", .up), "d0")
        XCTAssertEqual(go("l2", .up), "d4")
        XCTAssertEqual(go("l0", .up), "d3")
        XCTAssertNil(go("d1", .up))
        // A selection that's no longer listed starts again at the first theme.
        XCTAssertEqual(go("gone", .down), "d0")
    }

    func testOneColumnMovesLikeAList() {
        let gallery = ThemeGallery([theme("a", light: false), theme("b", light: false), theme("c", light: true)], columns: 0)
        XCTAssertEqual(gallery.columns, 1)
        XCTAssertEqual(gallery.theme(after: "a", .down), "b")
        XCTAssertEqual(gallery.theme(after: "b", .down), "c")
        XCTAssertEqual(gallery.theme(after: "c", .up), "b")
    }
}
