import XCTest
@testable import YmuxCore

final class ColorfulWorkspaceThemeTests: XCTestCase {
    private let themes: [(id: String, light: Bool)] = [
        ("ayu-mirage", false), ("gruvbox-material-light", true), ("melange-dark", false),
        ("melange-light", true), ("vscode-red", false),
    ]

    func testThemesResolveByStableIDAndAppearInTheExpectedGalleryGroup() throws {
        let gallery = ThemeGallery(WorkspaceTheme.allCases, columns: 3)
        for (id, light) in themes {
            XCTAssertEqual(WorkspaceTheme.allCases.filter { $0.id == id }.count, 1, id)
            let theme = WorkspaceTheme.resolve(id)
            XCTAssertEqual(theme.id, id)
            XCTAssertEqual(theme.isLightAppearance, light, id)
            XCTAssertEqual(theme.isLightTerminal, light, id)
            let group = try XCTUnwrap(gallery.groups.first { $0.title == (light ? "Light" : "Dark") })
            XCTAssertTrue(group.themes.contains(theme), id)
            XCTAssertEqual(try theme.validatedColors(), theme, id)
            XCTAssertEqual(Set(try XCTUnwrap(theme.roles).keys), Set(WorkspaceTheme.Role.allCases.map(\.rawValue)), id)
            XCTAssertEqual(Set(try XCTUnwrap(theme.syntax).keys), Set(WorkspaceTheme.SyntaxToken.allCases.map(\.rawValue)), id)
            XCTAssertEqual(theme.terminalPalette?.count, 16, id)
        }
    }

    func testTextAndStatusesReadOnWorkspaceSurfaces() {
        for (id, _) in themes {
            let theme = WorkspaceTheme.resolve(id)
            let backgrounds = [theme.background, theme.canvas, theme.surface, theme.raised,
                               theme.color(.sidebar), theme.color(.selection)]
            for background in backgrounds {
                assertContrast(theme.color(.text), background, atLeast: 7, "\(id) text")
                assertContrast(theme.color(.secondaryText), background, atLeast: 4.5, "\(id) secondary text")
                assertContrast(theme.color(.mutedText), background, atLeast: 3, "\(id) muted text")
                assertContrast(theme.color(.danger), background, atLeast: 4.5, "\(id) error")
                assertContrast(theme.color(.attention), background, atLeast: 4.5, "\(id) warning")
            }
            for background in [theme.background, theme.surface, theme.color(.sidebar)] {
                let attention = theme.color(.attention)
                let fill = WorkspaceTheme.mix(attention, background, theme.attentionPanelOpacity(over: background).fill)
                assertContrast(attention, fill, atLeast: 4.5, "\(id) warning on tinted panel")
            }
            let badges = [0.0, 0.5, 1.0].map { theme.needsYouBadge(age: $0) }
            for fill in badges + [theme.accent] {
                assertContrast(WorkspaceTheme.label(on: fill), fill, atLeast: 4.5, "\(id) filled label")
            }
        }
        let red = WorkspaceTheme.vsCodeRed
        assertContrast(red.color(.danger), red.accent, atLeast: 3,
                       "VS Code Red distinguishes its pale error text from red controls")
    }

    func testReviewColorsAndTerminalTextStayReadable() throws {
        for (id, light) in themes {
            let theme = WorkspaceTheme.resolve(id)
            for base in [theme.code, theme.color(.addedLine), theme.color(.removedLine)] {
                assertContrast(theme.color(.text), base, atLeast: 7, "\(id) code text")
                assertContrast(theme.color(.codeComment), base, atLeast: 4.5, "\(id) comment")
                for (token, color) in ReviewPage.syntaxColors(theme) where token != "comment" {
                    assertContrast(color, base, atLeast: base == theme.code ? 4.5 : 3, "\(id) \(token)")
                }
            }
            assertContrast(theme.foreground, theme.terminal, atLeast: 7, "\(id) terminal text")
            for (index, color) in try XCTUnwrap(theme.terminalPalette).enumerated() where light || index > 0 {
                assertContrast(color, theme.terminal, atLeast: 3, "\(id) ANSI \(index)")
            }
        }
    }

    private func assertContrast(_ foreground: String, _ background: String, atLeast ratio: Double,
                                _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(foreground, background), ratio,
                                    "\(message) #\(foreground) on #\(background)", file: file, line: line)
    }
}
