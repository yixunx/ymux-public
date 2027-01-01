import XCTest
@testable import YmuxCore

final class AgentPanelThemeTests: XCTestCase {
    func testFocusedHeadersFollowEachPanesTextColor() {
        for (id, sidebar, main, agent) in [
            ("github-light", "eaecef", "f3f3f4", "e5e7ea"),
            ("solarized-dark", "0c2c35", "0e3641", "0c2c35"),
            ("monokai", "292a26", "32332d", "292a26"),
        ] {
            let theme = WorkspaceTheme.resolve(id)
            let panel = theme.agentPanelTheme()
            XCTAssertEqual(theme.focusedHeaderBackground(from: theme.color(.sidebar), increasedContrast: false), sidebar)
            XCTAssertEqual(theme.focusedHeaderBackground(from: theme.background, increasedContrast: false), main)
            XCTAssertEqual(panel.focusedHeaderBackground(from: panel.background, increasedContrast: false), agent)
        }
    }

    func testFocusedHeadersUseEachPanesBackgroundAndRemainReadable() {
        for theme in WorkspaceTheme.allCases {
            for increased in [false, true] {
                let panel = theme.agentPanelTheme(increasedContrast: increased)
                let distance: Double = increased ? 10 : (theme.isLightAppearance ? 4 : 5)
                for (palette, base) in [(theme, theme.color(.sidebar)), (theme, theme.background), (panel, panel.background)] {
                    let header = palette.focusedHeaderBackground(from: base, increasedContrast: increased)
                    let delta = WorkspaceTheme.lightness(header) - WorkspaceTheme.lightness(base)
                    let label = "\(theme.id) \(base) → \(header), increased contrast: \(increased)"
                    XCTAssertEqual(delta, theme.isLightAppearance ? -distance : distance, accuracy: 0.5, label)
                    XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(palette.color(.text), header), 4.5, label)
                }
            }
        }
    }

    func testEveryBuiltInHasDistinctLayersAndReadableInk() throws {
        XCTAssertEqual(WorkspaceTheme.allCases.count, 41)
        for theme in WorkspaceTheme.allCases {
            let panel = theme.agentPanelTheme()
            let id = theme.id
            func separation(_ hex: String) -> Double {
                abs(WorkspaceTheme.lightness(hex) - WorkspaceTheme.lightness(panel.background))
            }
            XCTAssertEqual(panel.background, theme.color(.agentPanel), id)
            XCTAssertEqual(panel.terminal, theme.terminal, id)
            XCTAssertEqual(panel.terminalPalette, theme.terminalPalette, id)
            XCTAssertEqual(panel.color(.selection), theme.color(.selection), id)
            XCTAssertEqual(try panel.validatedColors(), panel, id)
            XCTAssertTrue((3...5.5).contains(separation(theme.background)), id)
            XCTAssertGreaterThanOrEqual(separation(panel.surface), 2.5, id)
            XCTAssertGreaterThanOrEqual(separation(panel.code), 2, id)
            XCTAssertGreaterThanOrEqual(separation(panel.color(.border)), 4, id)
            if theme.isLightAppearance {
                XCTAssertLessThanOrEqual(WorkspaceTheme.lightness(panel.surface), WorkspaceTheme.lightness(theme.background), id)
            }
            let strong = theme.agentPanelTheme(increasedContrast: true)
            let floors: [WorkspaceTheme.Role: Double] = [
                .text: 7, .secondaryText: 4.5, .mutedText: 3, .attention: 4.5, .danger: 4.5, .link: 4.5,
            ]
            for (role, floor) in floors {
                for variant in [panel, strong] {
                    XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(variant.color(role), variant.background), floor, "\(id) \(role)")
                }
                if WorkspaceTheme.contrast(theme.color(role), panel.background) >= floor,
                   WorkspaceTheme.contrast(theme.color(role), theme.agentPanelPalette(increasedContrast: true).band) >= floor {
                    XCTAssertEqual(strong.color(role), theme.color(role), "\(id) \(role)")
                }
                for base in [panel.surface, panel.code, panel.color(.addedLine), panel.color(.removedLine), panel.color(.selection)] {
                    let original = WorkspaceTheme.contrast(theme.color(role), base)
                    XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(panel.color(role), base), min(floor, original), "\(id) \(role) on \(base)")
                }
            }
        }
    }

    func testBandAndSemanticInks() throws {
        for source in WorkspaceTheme.allCases {
            for increased in [false, true] {
                let (panel, band, strong) = source.agentPanelPalette(increasedContrast: increased)
                XCTAssertNotEqual(band, source.background, source.id)
                let step = WorkspaceTheme.lightness(band) - WorkspaceTheme.lightness(panel.background)
                XCTAssertEqual(step, source.isLightAppearance ? -3.5 : 6, accuracy: 0.5, source.id)
                for ground in [panel.background, band] {
                    for role in [WorkspaceTheme.Role.text, .secondaryText, .link, .mutedText] {
                        let floor = role == .text ? 7.0 : role == .mutedText ? 3.0 : 4.5
                        XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(panel.color(role), ground), floor, "\(source.id) \(role)")
                    }
                    XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(strong, ground), 7, source.id)
                    for token in ["title", "string", "bullet"] {
                        let ink = try XCTUnwrap(panel.syntax?[token])
                        XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(ink, ground), 4.5, "\(source.id) \(token)")
                        if token != "bullet", ink != panel.color(.text) {
                            XCTAssertGreaterThanOrEqual(WorkspaceTheme.deltaE2000(ink, panel.color(.danger)), 15)
                            XCTAssertGreaterThanOrEqual(WorkspaceTheme.deltaE2000(ink, panel.color(.attention)), token == "title" ? 15 : 12)
                        }
                    }
                }
            }
        }
        let dark = WorkspaceTheme.resolve("flexoki-dark").agentPanelPalette()
        XCTAssertEqual(dark.band, "201f1e")
        XCTAssertEqual(dark.theme.syntax?["title"], "9387cc")
        XCTAssertEqual(WorkspaceTheme.everforestLight.agentPanelPalette().band, "e4e1cc")
    }

    func testCombinedProposalAndBoundaryDirections() {
        let light = WorkspaceTheme.everforestLight.agentPanelTheme()
        XCTAssertEqual(light.background, "efebd4")
        XCTAssertEqual(light.color(.text), "3a4348")
        XCTAssertEqual(light.color(.secondaryText), "4f5c63")
        XCTAssertEqual(WorkspaceTheme.githubLight.agentPanelBackground, "f1f3f5")
        XCTAssertEqual(WorkspaceTheme.black.agentPanelBackground, "101010")
        XCTAssertGreaterThanOrEqual(WorkspaceTheme.lightness(WorkspaceTheme.black.agentPanelBackground), 4.5)
        let dark = WorkspaceTheme.resolve("melange-dark")
        XCTAssertLessThan(WorkspaceTheme.lightness(dark.agentPanelBackground), WorkspaceTheme.lightness(dark.background))
        var nearWhite = WorkspaceTheme.githubLight
        nearWhite.background = "fafafa"
        nearWhite.roles?["sidebar"] = "ffffff"
        XCTAssertLessThan(WorkspaceTheme.lightness(nearWhite.agentPanelBackground), WorkspaceTheme.lightness(nearWhite.background))
    }

    func testOptionalAgentPanelInCustomAndFileThemes() throws {
        var custom = WorkspaceTheme.classic.duplicate()
        custom.roles = nil
        XCTAssertNil(try custom.validatedCustomTheme().roles)
        func file() throws -> WorkspaceTheme {
            try ThemeFiles.theme(Data(ThemeFiles.json(custom).utf8), name: "panel")
        }
        XCTAssertNil(try file().roles)
        XCTAssertEqual(try file().agentPanelBackground, custom.agentPanelBackground)
        custom.roles = ["agentPanel": "123ABC"]
        XCTAssertEqual(try file().agentPanelBackground, "123abc")
        XCTAssertEqual(try custom.validatedCustomTheme().agentPanelTheme().background, "123abc")
        custom.roles = ["agentPanel": custom.background]
        custom.surface = custom.background
        custom.code = custom.background
        let panel = custom.agentPanelTheme()
        XCTAssertEqual(panel.background, custom.background)
        XCTAssertNotEqual(panel.surface, custom.background)
        XCTAssertEqual(panel.code, panel.surface)
        custom.roles = ["agentPanel": "#nope"]
        XCTAssertThrowsError(try custom.validatedCustomTheme())
        XCTAssertThrowsError(try file())
    }
}
